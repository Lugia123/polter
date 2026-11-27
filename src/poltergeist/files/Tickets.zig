//! What a host holds to read and edit one file of a workdir: a ticket (task
//! 2573 C7, `polter-artifacts/2145/PLAN.md` §1.2 "宿主怎么拿字节" and "写只有一条路").
//!
//! **The host reads the bytes itself** (a video wants ranges, a big file is
//! streamed), so the core hands out a *capability* instead: `open` checks the
//! file with `Access`, and answers a `token` that nobody can guess. The token
//! is bound to one workdir and one scope. Every time the host is about to read
//! it comes back to `resolve`, which judges the path against **this ticket's**
//! scope again and answers the real path -- or a refusal. The host reads only
//! the path it was given.
//!
//! **Writing is `propose` then `commit`**, on `Write`. A proposal is kept here
//! (the core's, not the host's) and is named by an id that is as unguessable
//! as the token, because it is what a write is done with.
//!
//! **Outside, missing, a token that never was, and a token that was closed are
//! all one answer**, `refused`, for the reason `Access` gives: whether
//! something exists is not the asker's business. The reason is in the log.
//!
//! **A ticket does not live for ever.** `close` ends one; and there are never
//! more than `max_tickets` -- a host that forgot to close loses the oldest,
//! which is then a ticket that was closed. A ticket keeps at most
//! `max_proposals` proposals, the oldest dropped the same way.
//!
//! Not an agent's tool and not for plugins: only a host asks (see `rpc.zig`).

const Tickets = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Access = @import("Access.zig");
const Text = @import("Text.zig");
const Write = @import("Write.zig");
const Merge = @import("Merge.zig");
const Listing = @import("Listing.zig");

const log = std.log.scoped(.poltergeist);

pub const max_tickets: usize = 64;
pub const max_proposals: usize = 4;

/// The workdir a ticket is made for, as the app knows it.
pub const Workdir = struct {
    /// Real.
    path: []const u8,
    /// `Workdirs.Dir.readable` was false.
    too_wide: bool,
};

pub const Refusal = enum {
    /// A token or a proposal id that is not (or no longer) held.
    no_ticket,
    /// The workdir id names nothing.
    no_workdir,
    /// `Access` said no; the reason is `Access.Refusal`.
    access,
    /// The ticket is not for a file that can be edited.
    not_editable,
    /// `base_version` is not the version the ticket was opened on.
    stale_base,
    /// The ticket was not opened as an editor: no matched plugin declared
    /// `edits`, so this preview may look and not write (task 3493).
    read_only,
};

const Entry = struct {
    arena: std.heap.ArenaAllocator,
    token: [32]u8,
    workdir: []const u8,
    too_wide: bool,
    scope: Access.Scope,
    /// Real: the file the ticket was made for.
    anchor: []const u8,
    /// Set for a text file that may be edited.
    base: ?Write.Disk,
    /// Why it may not be edited, in the words `open` already answers with.
    /// **Kept on the entry rather than worked out again by `resolve`**: the
    /// two moments can disagree (a file that could not be read at open and
    /// reads now), and a resolve that invented a second reason would be a
    /// second answer about the same file. Null means `base` is set.
    not_editable: ?[]const u8,
    /// **The editing capability, and not the file's own text editability.**
    /// Only `openPreview` binds this, and only from a matched plugin whose
    /// manifest declared `edits: true` (task 3493). A ticket made by `open`
    /// alone -- an agent's, a host's non-preview read, a read-only plugin's
    /// page -- has `edits: false` and cannot `propose`/`commit` no matter
    /// what the page asks. This is the first door; the host's native
    /// confirmation is the second.
    edits: bool,
    /// The plugin key the capability was bound to, when `edits` is true.
    /// `resolve` answers it so the host can compare it with the page it
    /// actually loaded: a ticket says "edit-text may write", not "any page
    /// holding this ticket may".
    edit_plugin: ?[]const u8,
    proposals: std.ArrayListUnmanaged(Held) = .empty,
};

const Held = struct {
    id: [32]u8,
    arena: std.heap.ArenaAllocator,
    proposal: Write.Proposal,
};

gpa: Allocator,
io: Io,
entries: std.ArrayListUnmanaged(*Entry) = .empty,

pub fn init(gpa: Allocator, io: Io) Tickets {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(self: *Tickets) void {
    while (self.entries.items.len > 0) self.drop(0);
    self.entries.deinit(self.gpa);
}

/// How many tickets are held.
pub fn count(self: *const Tickets) usize {
    return self.entries.items.len;
}

fn drop(self: *Tickets, i: usize) void {
    const e = self.entries.orderedRemove(i);
    log.info("files: drop token=0x{x:0>16} held_after={d}", .{ shortId(&e.token), self.entries.items.len });
    for (e.proposals.items) |*h| h.arena.deinit();
    e.proposals.deinit(self.gpa);
    var arena = e.arena;
    arena.deinit();
    self.gpa.destroy(e);
}

fn newId(self: *Tickets) [32]u8 {
    var raw: [16]u8 = undefined;
    self.io.random(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

fn find(self: *Tickets, token: []const u8) ?*Entry {
    for (self.entries.items) |e| if (std.mem.eql(u8, &e.token, token)) return e;
    return null;
}

/// **A short, non-reversible id for a diagnostic line** (task 3493): the
/// token and proposal id are capabilities, so the log carries a 64-bit
/// FNV-1a of them and never the string. The host uses the same function and
/// the same `0x{x:0>16}` spelling, so the two logs can be lined up.
fn shortId(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

// -------------------------------------------------------------- the answers

/// An answer is JSON text in the caller's arena. A success has no `refused`
/// key; a refusal has nothing but `refused` and `why`.
fn refused(arena: Allocator, r: Refusal, why: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"refused\":\"{s}\",\"why\":{f}}}", .{ @tagName(r), std.json.fmt(why, .{}) });
}

fn refusedAccess(arena: Allocator, a: Access.Refusal) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"refused\":\"access\",\"reason\":\"{s}\",\"why\":{f}}}", .{
        @tagName(a), std.json.fmt(a.say(), .{}),
    });
}

fn noTicket(arena: Allocator) Allocator.Error![]const u8 {
    return refused(arena, .no_ticket, "there is no such ticket");
}

fn versionText(arena: Allocator, v: Write.Version) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{d}:{d}:{x}", .{ v.size, v.mtime_ns, &v.sha256 });
}

fn sameVersion(arena: Allocator, v: Write.Version, text: []const u8) Allocator.Error!bool {
    return std.mem.eql(u8, try versionText(arena, v), text);
}

// -------------------------------------------------------------------- open

/// `path`: absolute, or relative to the workdir. `scope` is what *later*
/// `resolve` calls on this ticket may reach; the file itself is always
/// checked against the whole workdir.
pub fn open(
    self: *Tickets,
    arena: Allocator,
    wd: Workdir,
    path: []const u8,
    scope: Access.Scope,
) Allocator.Error![]const u8 {
    const verdict = try Access.resolve(arena, self.io, .{
        .workdir = wd.path,
        .path = path,
        .scope = .workdir,
        .too_wide = wd.too_wide,
    });
    const real = switch (verdict) {
        .ok => |r| r,
        .refuse => |a| return refusedAccess(arena, a),
    };

    const e = try self.gpa.create(Entry);
    e.* = .{
        .arena = .init(self.gpa),
        .token = self.newId(),
        .workdir = undefined,
        .too_wide = wd.too_wide,
        .scope = scope,
        .anchor = undefined,
        .base = null,
        .not_editable = null,
        .edits = false,
        .edit_plugin = null,
    };
    errdefer {
        e.arena.deinit();
        self.gpa.destroy(e);
    }
    const ea = e.arena.allocator();
    e.workdir = try ea.dupe(u8, wd.path);
    e.anchor = try ea.dupe(u8, real.path);

    // What the file is: a sample, as `Text` takes it.
    var info: ?Text.Info = null;
    var not_editable: ?[]const u8 = null;
    if (real.kind == .file) {
        const sample = readSample(arena, self.io, real.path) catch null;
        if (sample) |bytes| {
            const i = Text.sniff(bytes, real.size);
            info = i;
            if (Text.notEditable(std.fs.path.basename(real.path), real.size, i)) |why| {
                not_editable = why.say();
            } else switch (try Write.begin(ea, self.io, .{ .workdir = e.workdir, .too_wide = wd.too_wide }, real.path)) {
                .ok => |d| e.base = d,
                .failed => |f| not_editable = f.say(),
            }
        } else not_editable = "it could not be read";
    } else not_editable = "it is a directory";
    e.not_editable = not_editable;

    try self.entries.append(self.gpa, e);
    errdefer _ = self.entries.pop();
    log.info("files: open token=0x{x:0>16} held={d}", .{ shortId(&e.token), self.entries.items.len });
    // The cap: the oldest goes, and is then a ticket that was closed.
    if (self.entries.items.len > max_tickets)
        log.info("files: cap reached held={d} max={d}", .{ self.entries.items.len, max_tickets });
    while (self.entries.items.len > max_tickets) self.drop(0);

    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("{{\"token\":\"{s}\",\"info\":{{", .{&e.token}) catch return error.OutOfMemory;
    try writeInfo(w, real, info);
    try writeEditInfo(w, arena, e);
    w.writeAll("}}") catch return error.OutOfMemory;
    return out.written();
}

/// The three fields that say whether the ticket may write the file, and what
/// version an editor must propose against. **One writer for the two answers
/// that carry them**: `open` puts it inside `info`, `resolve` puts it beside
/// `path` for the ticket's own file -- the page's `info()` call is the second
/// one, and before it carried these it could not name the version to save
/// against and every save came back `stale_base`.
fn writeEditInfo(w: *Io.Writer, arena: Allocator, e: *const Entry) Allocator.Error!void {
    w.print(",\"editable\":{},\"not_editable\":", .{e.base != null}) catch return error.OutOfMemory;
    if (e.not_editable) |n|
        w.print("{f}", .{std.json.fmt(n, .{})}) catch return error.OutOfMemory
    else
        w.writeAll("null") catch return error.OutOfMemory;
    w.writeAll(",\"version\":") catch return error.OutOfMemory;
    if (e.base) |b|
        w.print("{f}", .{std.json.fmt(try versionText(arena, b.version), .{})}) catch return error.OutOfMemory
    else
        w.writeAll("null") catch return error.OutOfMemory;
}

/// The **capability**, beside the text's editability: may this preview ask to
/// write, and which plugin was bound to it. **Only `resolve` writes these**,
/// and only for the ticket's own file: the `open` answer is made before
/// `openPreview` binds the matched plugin, so putting a "no" in it would be a
/// wrong answer for the ticket the host then holds. A page's `info()` is
/// `resolve("")`, which is where it reads the real one.
fn writeCapability(w: *Io.Writer, e: *const Entry) Allocator.Error!void {
    w.print(",\"can_edit\":{},\"edit_plugin\":", .{e.edits}) catch return error.OutOfMemory;
    if (e.edit_plugin) |k|
        w.print("{f}", .{std.json.fmt(k, .{})}) catch return error.OutOfMemory
    else
        w.writeAll("null") catch return error.OutOfMemory;
}

/// The fields that say what a file *is* -- its name, kind, size, mtime and,
/// when it could be sampled, what kind of text it holds -- written the one way
/// both `open`'s `info` and `resolve`'s answer carry them.
///
/// **One writer rather than two copies of the same seven fields.** They are
/// the same names in the same spellings on both answers, and two copies would
/// drift -- which is exactly how a preview page came to be told a file's kind
/// and size but not its encoding, and so drew every text file as "not text"
/// (task 2792).
///
/// `info` is null for a directory and for a file whose sample could not be
/// read. Both are "there is nothing to say about its text", and neither is a
/// guess: a `.file`-shaped answer with no sample is not a claim that the file
/// is text.
///
/// **No trailing comma**: what follows these fields is the caller's, and the
/// two callers differ (`open` adds `editable`, `resolve` closes the object).
/// A writer that ended in a comma would put one of them in front of a `}`.
fn writeInfo(w: *Io.Writer, real: Access.Resolved, info: ?Text.Info) Allocator.Error!void {
    w.print("\"name\":{f},\"kind\":\"{s}\",\"size\":{d},\"mtime_ns\":\"{d}\",", .{
        std.json.fmt(std.fs.path.basename(real.path), .{}),
        @tagName(real.kind),
        real.size,
        real.mtime_ns,
    }) catch return error.OutOfMemory;
    if (info) |i| {
        w.print("\"encoding\":\"{s}\",\"eol\":\"{s}\"", .{ @tagName(i.encoding), @tagName(i.eol) }) catch return error.OutOfMemory;
    } else w.writeAll("\"encoding\":null,\"eol\":null") catch return error.OutOfMemory;
}

fn readSample(arena: Allocator, io: Io, path: []const u8) !?[]const u8 {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const buf = try arena.alloc(u8, Text.sample_len);
    const n = try f.readPositionalAll(io, buf, 0);
    return buf[0..n];
}

// ----------------------------------------------------------------- resolve

/// `rel`: relative to the directory of the ticket's file (an `<img src>` in a
/// markdown file), or absolute; empty is the file itself. Judged against this
/// ticket's scope **every time**.
pub fn resolve(self: *Tickets, arena: Allocator, token: []const u8, rel: []const u8) Allocator.Error![]const u8 {
    const e = self.find(token) orelse {
        log.info("files: resolve no_ticket token=0x{x:0>16} held={d}", .{ shortId(token), self.entries.items.len });
        return noTicket(arena);
    };
    const path = if (rel.len == 0)
        e.anchor
    else if (std.fs.path.isAbsolute(rel))
        rel
    else
        try std.fs.path.join(arena, &.{ std.fs.path.dirname(e.anchor) orelse e.workdir, rel });
    const verdict = try Access.resolve(arena, self.io, .{
        .workdir = e.workdir,
        .path = path,
        .scope = e.scope,
        .anchor = e.anchor,
        .too_wide = e.too_wide,
    });
    switch (verdict) {
        .refuse => |a| return refusedAccess(arena, a),
        .ok => |r| {
            // **What the file is, not only where it is.** A host that drew
            // this answer as a preview was told the path, kind, size and mtime
            // and nothing else, so a page asking `info` about a text file had
            // no `encoding` to read and drew it as "not text" (task 2792).
            // The same fields `open` answers, from the same writer.
            //
            // **Read now, every time, and never remembered on the ticket.**
            // `resolve` is what a host comes back to before it reads, so this
            // is the answer that is fresh; a cached one would describe the
            // file as it was when the ticket was made, and a file that changed
            // since would be previewed as its old self. The sample is this
            // call's own and nothing on `Entry` moves -- in particular the
            // ticket's `base` and version, which are about *writing* and are
            // not what this question is.
            var info: ?Text.Info = null;
            if (r.kind == .file) {
                if (readSample(arena, self.io, r.path) catch null) |bytes| info = Text.sniff(bytes, r.size);
            }
            var out: Io.Writer.Allocating = .init(arena);
            const w = &out.writer;
            // `path` first: it is what the four fields below are about, it is
            // what every existing caller reads out of this answer, and it is
            // the one field `open`'s `info` does not carry (its ticket already
            // holds the real path).
            w.print("{{\"path\":{f},", .{std.json.fmt(r.path, .{})}) catch return error.OutOfMemory;
            try writeInfo(w, r, info);
            // **The ticket's own file, and only it.** `editable` and the
            // version are the ticket's, not the resolved path's: a sibling
            // read through `readRel` has no proposal to be made against, and
            // answering a version for it would invite one. A page's `info()`
            // is `resolve("")`, which is the anchor by definition.
            if (std.mem.eql(u8, r.path, e.anchor)) {
                try writeEditInfo(w, arena, e);
                try writeCapability(w, e);
            }
            w.writeAll("}") catch return error.OutOfMemory;
            return out.written();
        },
    }
}

// -------------------------------------------------------------------- list

/// What is directly inside the directory `rel` names, one level deep (task
/// 2668; `polter-artifacts/2145/PLAN.md` §2.5).
///
/// **A listing goes through the ticket exactly as a read does**, and for the
/// same reason: the path is judged against *this ticket's* workdir and scope
/// on this call, so a host cannot list a directory it has no ticket for.
///
/// ⚠️ **`rel` is relative to the ticket's own path, where `resolve`'s is
/// relative to the file's *directory*.** The two look alike and are not:
/// `resolve` answers where an `<img src>` in a file points, so it starts from
/// the directory the file is in; a listing starts from the thing the ticket
/// was made for, which is the directory being drawn. Joining a listing to
/// `dirname(anchor)` would make the second level of a tree come out of the
/// ticket's parent -- a subtree of the wrong directory, drawn without an
/// error. Empty `rel` is the ticket's own path: a ticket on a directory
/// lists that directory, which is what a host drawing a tree asks for.
///
/// The scope is the ticket's own and is never widened here: a `.file` ticket
/// is on one file, and a file is not a directory to list.
///
/// **A file is not a directory to list**, and the answer says which of the
/// two refusals it was -- `not_a_file` for a file, `unreadable` for a
/// directory that is there and cannot be opened. Folding them together would
/// make "that is a file" and "that could not be read" one message.
///
/// The order and what is left out are `Listing`'s.
pub fn list(self: *Tickets, arena: Allocator, token: []const u8, rel: []const u8) Allocator.Error![]const u8 {
    const e = self.find(token) orelse {
        log.debug("files: list on a ticket not held", .{});
        return noTicket(arena);
    };
    const path = if (rel.len == 0)
        e.anchor
    else if (std.fs.path.isAbsolute(rel))
        rel
    else
        try std.fs.path.join(arena, &.{ e.anchor, rel });
    const verdict = try Access.resolve(arena, self.io, .{
        .workdir = e.workdir,
        .path = path,
        .scope = e.scope,
        .anchor = e.anchor,
        .too_wide = e.too_wide,
    });
    const real = switch (verdict) {
        .refuse => |a| return refusedAccess(arena, a),
        .ok => |r| r,
    };
    if (real.kind != .directory)
        return refusedAccess(arena, .not_a_file);

    const answer = (try Listing.of(arena, self.io, real.path)) orelse
        return refusedAccess(arena, .unreadable);
    var out: Io.Writer.Allocating = .init(arena);
    Listing.writeJson(&out.writer, answer) catch return error.OutOfMemory;
    return out.written();
}

// ------------------------------------------------------------------- close

/// Ends the ticket and every proposal made on it. Closing one that is not
/// held is not an error: the answer is the same.
pub fn close(self: *Tickets, arena: Allocator, token: []const u8) Allocator.Error![]const u8 {
    for (self.entries.items, 0..) |e, i| if (std.mem.eql(u8, &e.token, token)) {
        log.info("files: close token=0x{x:0>16} held={d}", .{ shortId(token), self.entries.items.len });
        self.drop(i);
        break;
    };
    return arena.dupe(u8, "{\"closed\":true}");
}

/// Bind the editing plugin that won this file (task 3493). **Only
/// `openPreview` calls this**, from the matched manifest's own `edits`; a
/// ticket made by `open` alone has no editor.
///
/// **The key is kept only when the capability is granted.** A matched plugin
/// that did not declare `edits` is not an editor, and answering its key as
/// one would tell a host to trust a page that may not write. A key that is
/// not requested is not remembered; the ticket is still read-only.
pub fn bindEdit(self: *Tickets, token: []const u8, plugin: []const u8, edits: bool) Allocator.Error!void {
    const e = self.find(token) orelse return;
    e.edits = edits;
    e.edit_plugin = if (edits) try e.arena.allocator().dupe(u8, plugin) else null;
}

// ----------------------------------------------------------------- propose

pub fn propose(
    self: *Tickets,
    arena: Allocator,
    token: []const u8,
    full_text: []const u8,
    base_version: []const u8,
) Allocator.Error![]const u8 {
    const e = self.find(token) orelse {
        log.info("files: propose no_ticket token=0x{x:0>16} held={d}", .{ shortId(token), self.entries.items.len });
        return noTicket(arena);
    };
    const base = e.base orelse return refused(arena, .not_editable, "this file cannot be edited");
    if (!e.edits) return refused(arena, .read_only, "this preview is not an editor");
    if (!try sameVersion(arena, base.version, base_version))
        return refused(arena, .stale_base, "the file was opened on another version than this one");

    var pa: std.heap.ArenaAllocator = .init(self.gpa);
    errdefer pa.deinit();
    const a = pa.allocator();
    // Kept past this call, so it is the proposal's own memory.
    const mine = try a.dupe(u8, full_text);
    const target: Write.Target = .{ .workdir = e.workdir, .too_wide = e.too_wide };
    switch (try Write.propose(a, self.io, target, base, mine)) {
        .failed => |f| {
            pa.deinit();
            return failedJson(arena, f);
        },
        .ok => |p| return self.keep(arena, e, pa, p),
    }
}

fn keep(self: *Tickets, arena: Allocator, e: *Entry, pa: std.heap.ArenaAllocator, p: Write.Proposal) Allocator.Error![]const u8 {
    const id = self.newId();
    log.info("files: propose token=0x{x:0>16} proposal=0x{x:0>16} conflicts={d} disk_changed={} held_props={d}", .{
        shortId(&e.token), shortId(&id), p.merged.conflicts, p.disk_changed, e.proposals.items.len + 1,
    });
    try e.proposals.append(self.gpa, .{ .id = id, .arena = pa, .proposal = p });
    while (e.proposals.items.len > max_proposals) {
        var old = e.proposals.orderedRemove(0);
        old.arena.deinit();
    }
    return proposalJson(arena, &id, p);
}

fn proposalJson(arena: Allocator, id: []const u8, p: Write.Proposal) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    proposalWrite(w, id, p) catch return error.OutOfMemory;
    return out.written();
}

fn proposalWrite(w: *Io.Writer, id: []const u8, p: Write.Proposal) Io.Writer.Error!void {
    try w.print("{{\"proposal_id\":\"{s}\",\"disk_changed\":{},\"conflicts\":{d},\"whole_file\":{},\"segments\":[", .{
        id, p.disk_changed, p.merged.conflicts, p.merged.whole_file,
    });
    for (p.merged.segments, 0..) |s, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("{{\"kind\":\"{s}\"", .{@tagName(s.kind)});
        inline for (.{ "base", "mine", "theirs" }) |side| {
            try w.print(",\"{s}\":[", .{side});
            for (@field(s, side), 0..) |line, j| {
                if (j > 0) try w.writeAll(",");
                try w.print("{f}", .{std.json.fmt(line, .{})});
            }
            try w.writeAll("]");
        }
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

fn failedJson(arena: Allocator, f: Write.Failure) Allocator.Error![]const u8 {
    const kind: []const u8 = switch (f) {
        .gone => "gone",
        .refuse => "refuse",
        .not_editable => "not_editable",
        .mixed_eol => "mixed_eol",
        .read_only => "read_only",
        .permissions_unknown => "permissions_unknown",
        .unreadable => "unreadable",
        .write_failed => "write_failed",
    };
    return std.fmt.allocPrint(arena, "{{\"status\":\"failed\",\"failure\":\"{s}\",\"why\":{f}}}", .{
        kind, std.json.fmt(f.say(), .{}),
    });
}

// ------------------------------------------------------------------ commit

/// `choices`: one per conflict, as `Merge.assemble` wants them.
/// `restore_gone`: the user chose to put back a file that has gone.
pub fn commit(
    self: *Tickets,
    arena: Allocator,
    proposal_id: []const u8,
    choices: []const Merge.Choice,
    restore_gone: bool,
) Allocator.Error![]const u8 {
    var found: ?struct { e: *Entry, i: usize } = null;
    for (self.entries.items) |e| for (e.proposals.items, 0..) |h, i| {
        if (std.mem.eql(u8, &h.id, proposal_id)) found = .{ .e = e, .i = i };
    };
    const at = found orelse {
        var held_props: usize = 0;
        for (self.entries.items) |e| held_props += e.proposals.items.len;
        log.info("files: commit no_proposal proposal=0x{x:0>16} tickets={d} proposals={d}", .{
            shortId(proposal_id), self.entries.items.len, held_props,
        });
        return noTicket(arena);
    };
    const e = at.e;
    log.info("files: commit start token=0x{x:0>16} proposal=0x{x:0>16} choices={d}", .{
        shortId(&e.token), shortId(proposal_id), choices.len,
    });
    if (!e.edits) return refused(arena, .read_only, "this preview is not an editor");
    const held = &e.proposals.items[at.i];
    const target: Write.Target = .{ .workdir = e.workdir, .too_wide = e.too_wide };

    // **The work is done in the proposal's own arena.** What comes back when
    // the disk has moved is a new proposal built from this one's `base` and
    // `mine`, which are slices of it: the arena cannot be freed until the
    // new proposal is. It is kept for the new one, and grows by what one more
    // round of merging costs.
    const outcome = Write.commit(held.arena.allocator(), self.io, target, held.proposal, choices, .{ .restore_gone = restore_gone }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The choices do not fit the conflicts: the proposal is as it was.
        else => return std.fmt.allocPrint(arena, "{{\"status\":\"bad_choices\",\"why\":{f}}}", .{std.json.fmt(@errorName(err), .{})}),
    };
    switch (outcome) {
        .failed => |f| {
            log.info("files: commit failed token=0x{x:0>16} proposal=0x{x:0>16} why={s}", .{
                shortId(&e.token), shortId(proposal_id), f.say(),
            });
            return failedJson(arena, f);
        },
        .ok => |c| switch (c) {
            .written => |v| {
                log.info("files: commit written token=0x{x:0>16} proposal=0x{x:0>16}", .{
                    shortId(&e.token), shortId(proposal_id),
                });
                // The proposal is spent. What the file is now is the new base.
                var spent = e.proposals.orderedRemove(at.i);
                spent.arena.deinit();
                self.rebase(e);
                return std.fmt.allocPrint(arena, "{{\"status\":\"written\",\"version\":{f}}}", .{
                    std.json.fmt(try versionText(arena, v), .{}),
                });
            },
            .changed => |p| {
                // Nothing was written: the proposal now stands against the
                // disk as it is, under another id (the old one is spent).
                held.proposal = p;
                held.id = self.newId();
                log.info("files: commit changed token=0x{x:0>16} proposal=0x{x:0>16} new=0x{x:0>16} conflicts={d}", .{
                    shortId(&e.token), shortId(proposal_id), shortId(&held.id), p.merged.conflicts,
                });
                const body = try proposalJson(arena, &held.id, p);
                return std.fmt.allocPrint(arena, "{{\"status\":\"changed\",\"proposal\":{s}}}", .{body});
            },
        },
    }
}

/// After a write the ticket's base is the file as it now is, so the next
/// `propose` is against it. If it cannot be read the ticket is no longer
/// editable and the host opens the file again.
fn rebase(self: *Tickets, e: *Entry) void {
    const target: Write.Target = .{ .workdir = e.workdir, .too_wide = e.too_wide };
    const old = e.base orelse return;
    const ea = e.arena.allocator();
    const began = Write.begin(ea, self.io, target, old.path) catch {
        e.base = null;
        e.not_editable = "it could not be read";
        return;
    };
    switch (began) {
        .ok => |d| {
            e.base = d;
            e.not_editable = null;
        },
        .failed => |f| {
            e.base = null;
            e.not_editable = f.say();
        },
    }
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

fn tokenOf(v: std.json.Value) []const u8 {
    return v.object.get("token").?.string;
}

const Fixture = struct {
    tmp: testing.TmpDir,
    /// `<tmp>/w`, real.
    work: [:0]u8,
    arena: std.heap.ArenaAllocator,
    t: Tickets,

    fn init() !Fixture {
        var f: Fixture = .{
            .tmp = testing.tmpDir(.{}),
            .work = undefined,
            .arena = .init(testing.allocator),
            .t = .init(testing.allocator, testing.io),
        };
        errdefer f.tmp.cleanup();
        try f.tmp.dir.createDirPath(testing.io, "w/sub");
        try f.tmp.dir.createDirPath(testing.io, "other");
        f.work = try f.tmp.dir.realPathFileAlloc(testing.io, "w", testing.allocator);
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.t.deinit();
        testing.allocator.free(f.work);
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn a(f: *Fixture) Allocator {
        return f.arena.allocator();
    }

    fn wd(f: *Fixture) Workdir {
        return .{ .path = f.work, .too_wide = false };
    }

    fn put(f: *Fixture, sub: []const u8, data: []const u8) !void {
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = sub, .data = data });
    }

    fn get(f: *Fixture, sub: []const u8) ![]u8 {
        return f.tmp.dir.readFileAlloc(testing.io, sub, f.a(), .limited(1 << 24));
    }

    /// Make a file explicitly read-only; `setReadOnly` is POSIX's 0o444 and
    /// Windows' `FILE_ATTRIBUTE_READONLY`. The file-backed tests skip Windows
    /// (the attribute-on-a-handle case is the test seat's), the code path is
    /// the same.
    fn readOnly(f: *Fixture, sub: []const u8) !void {
        var file = try f.tmp.dir.openFile(testing.io, sub, .{});
        defer file.close(testing.io);
        try file.setPermissions(testing.io, Write.withReadOnly(Io.File.Permissions.default_file, true));
    }

    fn parse(f: *Fixture, text: []const u8) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, f.a(), text, .{});
    }

    /// Opens and returns the parsed answer.
    fn open(f: *Fixture, path: []const u8, scope: Access.Scope) !std.json.Value {
        return f.parse(try f.t.open(f.a(), f.wd(), path, scope));
    }

    /// **A ticket the tests may edit.** `open` alone is read-only since task
    /// 3493: the capability comes from `openPreview`'s matched plugin, so a
    /// unit test that bypasses that door binds it here, by name.
    fn bindEdit(f: *Fixture, token: []const u8) !void {
        try f.t.bindEdit(token, "edit-text", true);
    }

    fn isRefused(f: *Fixture, text: []const u8) !bool {
        const v = try f.parse(text);
        return v.object.get("refused") != null;
    }

    /// The refusal code of an answer, or `""` when it is a success. **A
    /// string and not `.?`**: a floor that breaks the gate makes the answer
    /// a success, and a test that panicked on the missing field would report
    /// a crash instead of "expected read_only, found success".
    fn refusalOf(v: std.json.Value) []const u8 {
        return if (v.object.get("refused")) |r| r.string else "";
    }
};

test "2573 C7: a ticket for a text file says what it is, and that it can be edited" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "one\ntwo\n");
    const v = try f.open("a.md", .file);
    const info = v.object.get("info").?.object;
    try testing.expectEqualStrings("a.md", info.get("name").?.string);
    try testing.expectEqualStrings("file", info.get("kind").?.string);
    try testing.expectEqual(@as(i64, 8), info.get("size").?.integer);
    try testing.expectEqualStrings("utf8", info.get("encoding").?.string);
    try testing.expectEqualStrings("lf", info.get("eol").?.string);
    try testing.expect(info.get("editable").?.bool);
    try testing.expect(info.get("not_editable").? == .null);
    try testing.expectEqual(@as(usize, 32), tokenOf(v).len);
    try testing.expectEqual(@as(usize, 1), f.t.count());
}

test "3493: resolve on the ticket's own file carries the version an editor proposes with" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "one\ntwo\n");
    const opened = try f.open("a.md", .file);
    const t = tokenOf(opened);
    // The page's `info()` is `resolve("")`; it must answer all three, and the
    // version must be the one `open` gave -- a page that had to guess one
    // would propose against the wrong text and hear `stale_base`.
    const r = try f.parse(try f.t.resolve(f.a(), t, ""));
    try testing.expect(r.object.get("editable").?.bool);
    try testing.expect(r.object.get("not_editable").? == .null);
    try testing.expectEqualStrings(
        opened.object.get("info").?.object.get("version").?.string,
        r.object.get("version").?.string,
    );
    // A sibling is not the ticket's file: no proposal can be made against it,
    // so neither field is invented for it.
    try f.put("w/b.md", "b");
    const sibling = try f.parse(try f.t.resolve(f.a(), t, "b.md"));
    try testing.expect(sibling.object.get("editable") == null);
    try testing.expect(sibling.object.get("version") == null);
}

test "3493: resolve says why the ticket's own file cannot be edited" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/bin.dat", "ab\x00cd");
    const t = tokenOf(try f.open("bin.dat", .file));
    const r = try f.parse(try f.t.resolve(f.a(), t, ""));
    try testing.expect(!r.object.get("editable").?.bool);
    try testing.expectEqualStrings("it is not text", r.object.get("not_editable").?.string);
    try testing.expect(r.object.get("version").? == .null);
}

test "3493: a read-only file is not editable, and the reason is the page's" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/ro.txt", "keep\n");
    try f.readOnly("w/ro.txt");
    const v = try f.open("ro.txt", .file);
    const info = v.object.get("info").?.object;
    try testing.expect(!info.get("editable").?.bool);
    try testing.expect(info.get("version").? == .null);
    try testing.expect(std.mem.indexOf(u8, info.get("not_editable").?.string, "read-only") != null);
    // Binding the editor does not make the file writable; the text-level
    // reason still wins.
    const t = tokenOf(v);
    try f.bindEdit(t);
    const p = try f.parse(try f.t.propose(f.a(), t, "changed\n", ""));
    try testing.expectEqualStrings("not_editable", p.object.get("refused").?.string);
    try testing.expectEqualStrings("keep\n", try f.get("w/ro.txt"));
}

test "3493: a file made read-only between propose and commit fails as read_only" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.txt", "keep\n");
    const v = try f.open("a.txt", .file);
    const t = tokenOf(v);
    try f.bindEdit(t);
    const ver = v.object.get("info").?.object.get("version").?.string;
    const p = try f.parse(try f.t.propose(f.a(), t, "changed\n", ver));
    try testing.expect(p.object.get("proposal_id") != null);
    try f.readOnly("w/a.txt");
    const c = try f.parse(try f.t.commit(f.a(), p.object.get("proposal_id").?.string, &.{}, false));
    try testing.expectEqualStrings("failed", c.object.get("status").?.string);
    try testing.expectEqualStrings("read_only", c.object.get("failure").?.string);
    try testing.expect(std.mem.indexOf(u8, c.object.get("why").?.string, "read-only") != null);
    try testing.expectEqualStrings("keep\n", try f.get("w/a.txt"));
}

test "3493: only a ticket bound to an editing plugin can propose, and the binding names the key" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "one\n");
    const v = try f.open("a.md", .file);
    const t = tokenOf(v);
    const ver = v.object.get("info").?.object.get("version").?.string;

    // **A ticket made by `open` alone is read-only**, even though the text
    // is editable: holding a ticket is not holding an editor.
    const denied = try f.parse(try f.t.propose(f.a(), t, "two\n", ver));
    try testing.expectEqualStrings("read_only", Fixture.refusalOf(denied));
    var r = try f.parse(try f.t.resolve(f.a(), t, ""));
    try testing.expect(!r.object.get("can_edit").?.bool);
    try testing.expect(r.object.get("edit_plugin").? == .null);

    // A matched plugin that did not declare `edits` binds no capability and
    // leaves no key behind: read-only is read-only.
    try f.t.bindEdit(t, "view-markdown", false);
    const still = try f.parse(try f.t.propose(f.a(), t, "two\n", ver));
    try testing.expectEqualStrings("read_only", Fixture.refusalOf(still));
    r = try f.parse(try f.t.resolve(f.a(), t, ""));
    try testing.expect(!r.object.get("can_edit").?.bool);
    try testing.expect(r.object.get("edit_plugin").? == .null);

    // The editor binds: the capability is true, the key is the plugin's, and
    // propose succeeds.
    try f.t.bindEdit(t, "edit-text", true);
    r = try f.parse(try f.t.resolve(f.a(), t, ""));
    try testing.expect(r.object.get("can_edit").?.bool);
    try testing.expectEqualStrings("edit-text", r.object.get("edit_plugin").?.string);
    const p = try f.parse(try f.t.propose(f.a(), t, "two\n", ver));
    try testing.expect(p.object.get("refused") == null);
    try testing.expect(p.object.get("proposal_id") != null);

    // The capability is the **ticket's**, not the file's: a second ticket on
    // the same file is still read-only until its own plugin is bound.
    const t2 = tokenOf(try f.open("a.md", .file));
    const second = try f.parse(try f.t.propose(f.a(), t2, "three\n", ver));
    try testing.expectEqualStrings("read_only", Fixture.refusalOf(second));
}

test "2573 C7: a file that cannot be edited says why, and has no version to propose against" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/bin.dat", "ab\x00cd");
    try f.put("w/sheet.xlsx", "PK");
    for ([_]struct { name: []const u8, why: []const u8 }{
        .{ .name = "bin.dat", .why = "it is not text" },
        .{ .name = "sheet.xlsx", .why = "it is a document format that is not safe to edit as text" },
    }) |c| {
        const v = try f.open(c.name, .file);
        const info = v.object.get("info").?.object;
        try testing.expect(!info.get("editable").?.bool);
        try testing.expectEqualStrings(c.why, info.get("not_editable").?.string);
        try testing.expect(info.get("version").? == .null);
        const p = try f.t.propose(f.a(), tokenOf(v), "x", "whatever");
        try testing.expect(try f.isRefused(p));
    }
}

test "2573 C7: opening a path outside the workdir, or one that is not there, is refused alike" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("other/secret.txt", "s");
    try f.put("w/real.txt", "r");
    try f.tmp.dir.symLink(testing.io, "../other/secret.txt", "w/leak.txt", .{});
    const cases = [_][]const u8{
        "../other/secret.txt", "nothing-here.txt", "leak.txt", "sub/../../other/secret.txt", "",
    };
    var first: ?[]const u8 = null;
    for (cases) |c| {
        const text = try f.t.open(f.a(), f.wd(), c, .file);
        const v = try f.parse(text);
        try testing.expect(v.object.get("refused") != null);
        try testing.expect(v.object.get("token") == null);
        if (first == null) first = v.object.get("reason").?.string else if (c.len > 0)
            try testing.expectEqualStrings(first.?, v.object.get("reason").?.string);
    }
    try testing.expectEqual(@as(usize, 0), f.t.count());
}

test "2573 C7: a workdir that is too wide to read refuses every open" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.txt", "a");
    const text = try f.t.open(f.a(), .{ .path = f.work, .too_wide = true }, "a.txt", .workdir);
    try testing.expect(try f.isRefused(text));
    try testing.expectEqual(@as(usize, 0), f.t.count());
}

test "2573 C7: resolve with scope file reaches the file and nothing beside it" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a");
    try f.put("w/b.md", "b");
    try f.put("w/sub/c.md", "c");
    const v = try f.open("a.md", .file);
    const t = tokenOf(v);
    // The file itself: empty, its own name, its absolute spelling.
    for ([_][]const u8{ "", "a.md", "./a.md", "sub/../a.md" }) |rel| {
        const r = try f.parse(try f.t.resolve(f.a(), t, rel));
        try testing.expect(r.object.get("refused") == null);
        try testing.expect(std.mem.endsWith(u8, r.object.get("path").?.string, "a.md"));
    }
    // A sibling, one down, one up, outside, absent: all refused.
    for ([_][]const u8{ "b.md", "sub/c.md", "../w/b.md", "../other", "nothing.md", "/etc/passwd" }) |rel| {
        try testing.expect(try f.isRefused(try f.t.resolve(f.a(), t, rel)));
    }
}

test "2573 C7: resolve with scope siblings reaches the directory of the file and not the next one" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a");
    try f.put("w/b.png", "b");
    try f.put("w/sub/c.md", "c");
    const t = tokenOf(try f.open("a.md", .siblings));
    const ok = try f.parse(try f.t.resolve(f.a(), t, "b.png"));
    try testing.expect(ok.object.get("refused") == null);
    for ([_][]const u8{ "sub/c.md", "../other/x", "../w/sub/c.md" }) |rel| {
        try testing.expect(try f.isRefused(try f.t.resolve(f.a(), t, rel)));
    }
}

test "2573 C7: resolve with scope workdir reaches the workdir and not what is above it" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a");
    try f.put("w/sub/c.md", "c");
    try f.put("other/x.md", "x");
    const t = tokenOf(try f.open("a.md", .workdir));
    const ok = try f.parse(try f.t.resolve(f.a(), t, "sub/c.md"));
    try testing.expect(ok.object.get("refused") == null);
    try testing.expect(try f.isRefused(try f.t.resolve(f.a(), t, "../other/x.md")));
}

test "2573 C7: a link inside the workdir that leads out of it is refused by resolve" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a");
    try f.put("other/secret.txt", "s");
    try f.tmp.dir.symLink(testing.io, "../other/secret.txt", "w/leak.txt", .{});
    const t = tokenOf(try f.open("a.md", .workdir));
    try testing.expect(try f.isRefused(try f.t.resolve(f.a(), t, "leak.txt")));
}

test "2792: resolve says what a text file is, not only where it is" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "one\ntwo\n");
    const t = tokenOf(try f.open("a.md", .workdir));
    const r = try f.parse(try f.t.resolve(f.a(), t, ""));

    // The four fields a `resolve` already answered with are all still here:
    // this fix adds to the answer, and a host reading the old ones goes on
    // working.
    try testing.expect(std.mem.endsWith(u8, r.object.get("path").?.string, "a.md"));
    try testing.expectEqualStrings("file", r.object.get("kind").?.string);
    try testing.expectEqual(@as(i64, 8), r.object.get("size").?.integer);
    try testing.expect(r.object.get("mtime_ns").?.string.len > 0);

    // And the two a preview page reads to decide whether it may draw the
    // file. Without them the page was told a text file's kind and size and
    // nothing about its text, and drew every one of them as "not text".
    try testing.expectEqualStrings("a.md", r.object.get("name").?.string);
    try testing.expectEqualStrings("utf8", r.object.get("encoding").?.string);
    try testing.expectEqualStrings("lf", r.object.get("eol").?.string);

    // **A binary answers the tag `binary`, not null.** The page tells "not
    // text" from "nothing was read" by that tag, so a null here would make
    // the two one answer and leave the page with nothing to refuse on --
    // which is the other half of the same bug.
    try f.put("w/bin.dat", "ab\x00cd");
    const b = try f.parse(try f.t.resolve(f.a(), tokenOf(try f.open("bin.dat", .file)), ""));
    try testing.expectEqualStrings("binary", b.object.get("encoding").?.string);
    try testing.expectEqualStrings("none", b.object.get("eol").?.string);
}

test "2792: resolve reads the sample on the call, so a file that changed is described as it is" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "one\n");
    const t = tokenOf(try f.open("a.md", .workdir));
    var r = try f.parse(try f.t.resolve(f.a(), t, ""));
    try testing.expectEqualStrings("utf8", r.object.get("encoding").?.string);
    try testing.expectEqual(@as(i64, 4), r.object.get("size").?.integer);

    // **The file changes behind the ticket's back.** A reading remembered on
    // the ticket would still say `utf8` and 4, and the page would draw this
    // file as its old self -- which is the one thing a preview must not do.
    try f.put("w/a.md", "\xEF\xBB\xBFone\n");
    r = try f.parse(try f.t.resolve(f.a(), t, ""));
    try testing.expectEqualStrings("utf8_bom", r.object.get("encoding").?.string);
    try testing.expectEqual(@as(i64, 7), r.object.get("size").?.integer);
}

test "2792: resolve does not dress a directory up as text" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a\n");
    const t = tokenOf(try f.open(".", .workdir));
    const r = try f.parse(try f.t.resolve(f.a(), t, ""));
    try testing.expectEqualStrings("directory", r.object.get("kind").?.string);
    try testing.expect(r.object.get("encoding").? == .null);
    try testing.expect(r.object.get("eol").? == .null);
}

test "2573 C7: a token that was never issued, and one that was closed, are refused" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a");
    const t = tokenOf(try f.open("a.md", .file));
    try testing.expect(!try f.isRefused(try f.t.resolve(f.a(), t, "")));
    try testing.expect(try f.isRefused(try f.t.resolve(f.a(), "0" ** 32, "")));
    try testing.expect(try f.isRefused(try f.t.resolve(f.a(), "", "")));

    _ = try f.t.close(f.a(), t);
    try testing.expectEqual(@as(usize, 0), f.t.count());
    try testing.expect(try f.isRefused(try f.t.resolve(f.a(), t, "")));
    try testing.expect(try f.isRefused(try f.t.propose(f.a(), t, "x", "v")));
    // Closing again, or closing a token that never was, changes nothing.
    _ = try f.t.close(f.a(), t);
    _ = try f.t.close(f.a(), "nope");
}

test "2573 C7: two tickets for one file are two tokens, and closing one leaves the other" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a");
    const t1 = tokenOf(try f.open("a.md", .file));
    const t2 = tokenOf(try f.open("a.md", .file));
    try testing.expect(!std.mem.eql(u8, t1, t2));
    _ = try f.t.close(f.a(), t1);
    try testing.expect(!try f.isRefused(try f.t.resolve(f.a(), t2, "")));
}

test "2573 C7: a host that never closes loses its oldest tickets, not the machine's memory" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a");
    const first = tokenOf(try f.open("a.md", .file));
    var i: usize = 0;
    while (i < max_tickets + 10) : (i += 1) _ = try f.t.open(f.a(), f.wd(), "a.md", .file);
    try testing.expectEqual(max_tickets, f.t.count());
    try testing.expect(try f.isRefused(try f.t.resolve(f.a(), first, "")));
}

test "2573 C7: propose then commit writes the file, and the next propose is against what was written" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "one\ntwo\nthree\n");
    const v = try f.open("a.md", .file);
    const t = tokenOf(v);
    try f.bindEdit(t);
    const ver = v.object.get("info").?.object.get("version").?.string;

    const p = try f.parse(try f.t.propose(f.a(), t, "one\n2\nthree\n", ver));
    try testing.expect(p.object.get("refused") == null);
    try testing.expect(!p.object.get("disk_changed").?.bool);
    try testing.expectEqual(@as(i64, 0), p.object.get("conflicts").?.integer);
    // Nothing is written by proposing.
    try testing.expectEqualStrings("one\ntwo\nthree\n", try f.get("w/a.md"));

    const c = try f.parse(try f.t.commit(f.a(), p.object.get("proposal_id").?.string, &.{}, false));
    try testing.expectEqualStrings("written", c.object.get("status").?.string);
    try testing.expectEqualStrings("one\n2\nthree\n", try f.get("w/a.md"));

    // The old version is no longer the base; the one written is.
    try testing.expect(try f.isRefused(try f.t.propose(f.a(), t, "x\n", ver)));
    const now = c.object.get("version").?.string;
    const p2 = try f.parse(try f.t.propose(f.a(), t, "one\n2\n3\n", now));
    try testing.expect(p2.object.get("refused") == null);
}

test "2573 C7: a proposal id is spent by its commit" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a\n");
    const v = try f.open("a.md", .file);
    try f.bindEdit(tokenOf(v));
    const ver = v.object.get("info").?.object.get("version").?.string;
    const p = try f.parse(try f.t.propose(f.a(), tokenOf(v), "b\n", ver));
    const id = p.object.get("proposal_id").?.string;
    _ = try f.t.commit(f.a(), id, &.{}, false);
    try testing.expect(try f.isRefused(try f.t.commit(f.a(), id, &.{}, false)));
    try testing.expect(try f.isRefused(try f.t.commit(f.a(), "0" ** 32, &.{}, false)));
}

test "2573 C7: closing the ticket drops its proposals, so they can no longer write" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a\n");
    const v = try f.open("a.md", .file);
    try f.bindEdit(tokenOf(v));
    const ver = v.object.get("info").?.object.get("version").?.string;
    const p = try f.parse(try f.t.propose(f.a(), tokenOf(v), "b\n", ver));
    _ = try f.t.close(f.a(), tokenOf(v));
    try testing.expect(try f.isRefused(try f.t.commit(f.a(), p.object.get("proposal_id").?.string, &.{}, false)));
    try testing.expectEqualStrings("a\n", try f.get("w/a.md"));
}

test "2573 C7: the disk changing before commit comes back as a new proposal, and nothing is written" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "one\ntwo\nthree\n");
    const v = try f.open("a.md", .file);
    try f.bindEdit(tokenOf(v));
    const ver = v.object.get("info").?.object.get("version").?.string;
    const p = try f.parse(try f.t.propose(f.a(), tokenOf(v), "ONE\ntwo\nthree\n", ver));
    try f.put("w/a.md", "one\ntwo\nTHREE!\n");
    const c = try f.parse(try f.t.commit(f.a(), p.object.get("proposal_id").?.string, &.{}, false));
    try testing.expectEqualStrings("changed", c.object.get("status").?.string);
    try testing.expectEqualStrings("one\ntwo\nTHREE!\n", try f.get("w/a.md"));
    const np = c.object.get("proposal").?.object;
    try testing.expect(np.get("disk_changed").?.bool);
    // The new one commits, and is another id.
    const id2 = np.get("proposal_id").?.string;
    try testing.expect(!std.mem.eql(u8, id2, p.object.get("proposal_id").?.string));
    const c2 = try f.parse(try f.t.commit(f.a(), id2, &.{}, false));
    try testing.expectEqualStrings("written", c2.object.get("status").?.string);
    try testing.expectEqualStrings("ONE\ntwo\nTHREE!\n", try f.get("w/a.md"));
}

test "2573 C7: a file that has gone is not put back unless the user chose to" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a\n");
    const v = try f.open("a.md", .file);
    try f.bindEdit(tokenOf(v));
    const ver = v.object.get("info").?.object.get("version").?.string;
    const p = try f.parse(try f.t.propose(f.a(), tokenOf(v), "b\n", ver));
    const id = p.object.get("proposal_id").?.string;
    try f.tmp.dir.deleteFile(testing.io, "w/a.md");
    const gone = try f.parse(try f.t.commit(f.a(), id, &.{}, false));
    try testing.expectEqualStrings("gone", gone.object.get("failure").?.string);
    try testing.expectError(error.FileNotFound, f.get("w/a.md"));
    const back = try f.parse(try f.t.commit(f.a(), id, &.{}, true));
    try testing.expectEqualStrings("written", back.object.get("status").?.string);
    try testing.expectEqualStrings("b\n", try f.get("w/a.md"));
}

test "2573 C7: choices that do not fit the conflicts leave the proposal where it was" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "one\ntwo\nthree\n");
    const v = try f.open("a.md", .file);
    try f.bindEdit(tokenOf(v));
    const ver = v.object.get("info").?.object.get("version").?.string;
    const p = try f.parse(try f.t.propose(f.a(), tokenOf(v), "ONE\ntwo\nthree\n", ver));
    try f.put("w/a.md", "uno\ntwo\nthree\n");
    // Both sides moved line one: the table has one conflict, and none is given.
    const c = try f.parse(try f.t.commit(f.a(), p.object.get("proposal_id").?.string, &.{}, false));
    try testing.expectEqualStrings("changed", c.object.get("status").?.string);
    const id2 = c.object.get("proposal").?.object.get("proposal_id").?.string;
    try testing.expectEqual(@as(i64, 1), c.object.get("proposal").?.object.get("conflicts").?.integer);
    const bad = try f.parse(try f.t.commit(f.a(), id2, &.{}, false));
    try testing.expectEqualStrings("bad_choices", bad.object.get("status").?.string);
    try testing.expectEqualStrings("uno\ntwo\nthree\n", try f.get("w/a.md"));
    const good = try f.parse(try f.t.commit(f.a(), id2, &.{.use_mine}, false));
    try testing.expectEqualStrings("written", good.object.get("status").?.string);
    try testing.expectEqualStrings("ONE\ntwo\nthree\n", try f.get("w/a.md"));
}

test "2573 C7: a ticket keeps a few proposals, and the oldest stops working" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a\n");
    const v = try f.open("a.md", .file);
    try f.bindEdit(tokenOf(v));
    const ver = v.object.get("info").?.object.get("version").?.string;
    var first: []const u8 = "";
    var i: usize = 0;
    while (i < max_proposals + 2) : (i += 1) {
        const p = try f.parse(try f.t.propose(f.a(), tokenOf(v), "b\n", ver));
        if (i == 0) first = p.object.get("proposal_id").?.string;
    }
    try testing.expect(try f.isRefused(try f.t.commit(f.a(), first, &.{}, false)));
    try testing.expectEqualStrings("a\n", try f.get("w/a.md"));
}

test "2668 S1: a ticket lists its own directory one level deep, in the core's order" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(testing.io, "w/sub");
    try f.put("w/sub/deep.md", "d\n");
    try f.put("w/a.md", "a\n");
    try f.put("w/.git", "x"); // a name that is excluded whatever it is
    try f.tmp.dir.createDirPath(testing.io, "other");
    try f.put("other/theirs.md", "t\n");

    // **The ticket is on the directory**, which is what a host drawing a
    // tree asks for: `files_open` with the directory as its path.
    const v = try f.open("sub", .workdir);
    const listed = try f.parse(try f.t.list(f.a(), tokenOf(v), ""));
    const names = listed.object.get("entries").?.array;
    // The level of `sub`: its own file, and nothing from beside or above it.
    try testing.expectEqual(@as(usize, 1), names.items.len);
    try testing.expectEqualStrings("deep.md", names.items[0].object.get("name").?.string);
    try testing.expect(!names.items[0].object.get("is_dir").?.bool);
    try testing.expectEqual(@as(i64, 0), listed.object.get("more").?.integer);

    // **A level below it by name**, from a ticket on the workdir itself:
    // `sub` first (a directory), then the file, and the excluded `.git` is
    // not there.
    const root = try f.open(".", .workdir);
    const top = try f.parse(try f.t.list(f.a(), tokenOf(root), ""));
    const rows = top.object.get("entries").?.array;
    try testing.expectEqual(@as(usize, 2), rows.items.len);
    try testing.expectEqualStrings("sub", rows.items[0].object.get("name").?.string);
    try testing.expect(rows.items[0].object.get("is_dir").?.bool);
    try testing.expectEqualStrings("a.md", rows.items[1].object.get("name").?.string);

    // **The second level comes out of the directory the ticket is on, not
    // out of its parent.** This is the one thing a listing does differently
    // from `resolve`, and getting it wrong draws the wrong subtree without
    // an error: `sub`'s level is `deep.md`, and the workdir's level is not
    // what comes back.
    const named = try f.parse(try f.t.list(f.a(), tokenOf(root), "sub"));
    try testing.expectEqual(@as(usize, 1), named.object.get("entries").?.array.items.len);
    try testing.expectEqualStrings("deep.md", named.object.get("entries").?.array.items[0].object.get("name").?.string);

    // **Out of the workdir is refused, not listed.** `sub/../..` is above the
    // workdir, and `../other` is beside it.
    try testing.expect(try f.isRefused(try f.t.list(f.a(), tokenOf(root), "../other")));
    try testing.expect(try f.isRefused(try f.t.list(f.a(), tokenOf(root), "sub/../..")));
}

test "2668 S1: a listing is judged against the ticket's own scope, and a file is not a directory" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(testing.io, "w/sub");
    try f.put("w/sub/b.md", "b\n");
    try f.put("w/a.md", "a\n");

    // A ticket on a file: a file is not a directory to list, and the answer
    // names that rather than "nothing there".
    const one = try f.open("a.md", .file);
    const file = try f.parse(try f.t.list(f.a(), tokenOf(one), ""));
    try testing.expectEqualStrings("not_a_file", file.object.get("reason").?.string);

    // A `.file` ticket on the workdir itself reaches the workdir and no
    // further: a directory *below* it is out of this ticket's scope.
    const here = try f.open(".", .file);
    try testing.expect(try f.isRefused(try f.t.list(f.a(), tokenOf(here), "sub")));
    const level = try f.parse(try f.t.list(f.a(), tokenOf(here), ""));
    try testing.expectEqual(@as(usize, 2), level.object.get("entries").?.array.items.len);

    // The same directory with the scope widened: now the level below it
    // lists, which is the whole point of a ticket's scope.
    const wide = try f.open(".", .workdir);
    const down = try f.parse(try f.t.list(f.a(), tokenOf(wide), "sub"));
    try testing.expectEqual(@as(usize, 1), down.object.get("entries").?.array.items.len);

    // A workdir that may not be read at all refuses a listing too.
    try testing.expect(try f.isRefused(try f.t.open(f.a(), .{ .path = f.work, .too_wide = true }, ".", .workdir)));
}

test "2668 S1: listing on a ticket that was never held, or one that was closed, is refused" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("w/a.md", "a\n");
    const v = try f.open("a.md", .workdir);
    try testing.expect(try f.isRefused(try f.t.list(f.a(), "00000000000000000000000000000000", "")));
    _ = try f.t.close(f.a(), tokenOf(v));
    try testing.expect(try f.isRefused(try f.t.list(f.a(), tokenOf(v), "")));
}
