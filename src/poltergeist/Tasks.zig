//! The panel: who is doing which piece of work, and how far along it is.
//!
//! **What this stores is "who is doing what", never "what the work is."**
//! A one-line title, the terminal responsible, open/closed/cancelled, a
//! progress word, and what kind of work it is. Nothing else, and the
//! shortness is the design rather than a stage it is passing through: see
//! `dev-docs/poltergeist/tasks.md`, which rewrote half of principle P7 to allow
//! this much and drew the line at exactly this much. A requirement, a
//! dependency, an acceptance criterion, a due date, a comment -- **anything
//! a one-line title cannot hold belongs to another carrier**, and there are
//! better ones. Adding a field here means going back and changing that
//! chapter first.
//!
//! ⚠️ **`kind` was added on 2026-09-09 and the chapter was changed first**,
//! which is the procedure this paragraph asks for rather than an exception
//! to it. The argument for it is not "one more field would be useful": it is
//! that a supervisor sorting a night's panel was doing it by reading titles,
//! and **a convention written into a title is not something anything can
//! filter on** -- which is the same reason the panel exists at all rather
//! than the instruction living in a terminal's scrollback.
//!
//! The reason it exists at all is attention. A command typed into a
//! terminal with `terminal_send` scrolls off, gets compacted away, and by
//! three in the morning the worker no longer knows what it was set to do.
//! That is the same argument that killed work modes (P5): a state that only
//! exists at the moment it is set is not a state. This is that argument
//! applied to "what was I given to do".
//!
//! A task belongs to a **group**, not to the world. The conversations view
//! switches groups in the left-hand column and tabs between chat and tasks
//! on the right, and changing tab must not change which group you are
//! looking at.
//!
//! Pure, the same way `Chat` is: no clock, no filesystem, and the only
//! allocation is the registry. **Cancellation's "tell the worker first" is
//! deliberately not in here** -- telling somebody is a side effect, and the
//! model would have to reach a terminal to do it. The host does the telling
//! and then calls `cancel`, which is what makes the order enforceable.

const Tasks = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const Bus = @import("Bus.zig");

pub const Id = Bus.Id;

/// A task's own number. Handed to agents, so it is small and readable.
pub const TaskId = u64;

/// Nobody is on it yet. Zero is the user's id in `Chat`, and a task can no
/// more be assigned to the person at the keyboard than a terminal can be,
/// so the value is free to mean "unassigned" here.
pub const nobody: Id = 0;

/// Where a task stands. Three, and there will not be a fourth: a state
/// machine with more arms in it is a task system, which is the thing this
/// chapter is not building.
pub const State = enum {
    /// Somebody is meant to be doing it.
    open,

    /// Done and checked off by the supervisor.
    closed,

    /// Called off before it was finished. The worker was told; see
    /// `dev-docs/poltergeist/tasks.md`.
    cancelled,
};

/// How far along. **An enum and not free text**, and that is the red line
/// doing its job rather than a matter of taste: a free-text progress field
/// is a second description, and a second description is how a panel that
/// stores "who is doing what" turns into one that stores the work itself.
/// It also answers the thing the supervisor actually asks -- "is anybody
/// stuck" -- without anybody reading prose. The prose still exists; it goes
/// in the group, where it is read once and recorded, and the report says
/// which task it is about.
pub const Progress = enum {
    /// Assigned, not started.
    queued,

    /// Being worked on.
    working,

    /// Stopped and waiting on something. The one value worth a
    /// supervisor's attention on sight.
    blocked,

    /// The worker believes it is finished. Not the same as `closed`:
    /// closing is the supervisor's word, after it has checked.
    done,
};

/// What kind of work this is, for a supervisor sorting a night's panel.
///
/// **Five values, four of them choosable**, and the fifth is the whole
/// reason this is an enum rather than a word in the title.
pub const Kind = enum {
    feature,
    bug,
    research,

    /// **A tier, not a fallback.** Nothing lands here by omission -- the
    /// field is required at creation -- because a field with a default
    /// arrives at "everything is other" inside a fortnight, and then it
    /// sorts nothing.
    other,

    /// **Tasks made before this field existed**, restored from the record.
    /// Not choosable: `task_create` refuses it.
    ///
    /// ⚠️ **The point of it being its own value rather than `other`** is
    /// that the two facts are different and, folded together, can never be
    /// separated again: "somebody looked and said other" and "this predates
    /// the question". Kept apart, "show me everything older than the field"
    /// is a query rather than an excavation.
    unset,

    /// Whether a caller may ask for this one.
    pub fn choosable(self: Kind) bool {
        return self != .unset;
    }
};

/// Whether a task is to have a worktree of its own (plan 12.1).
///
/// Four, not a bool, because the answers that look alike are not: `none` is
/// "this task does not use a tree" (research, a document, coordination),
/// `planned` is "it will, and none is made yet" -- the one that gets
/// forgotten -- and `made` is "it is there, the worktree ledger has it".
/// `unset` is a task recorded before there was the question.
pub const WorktreeState = enum {
    unset,
    none,
    planned,
    made,

    /// The default a kind has when the supervisor does not say.
    pub fn forKind(kind: Kind) WorktreeState {
        return switch (kind) {
            .feature, .bug => .planned,
            .research, .other, .unset => .none,
        };
    }
};

/// Whether a place in a task's squad has ever been filled.
///
/// Three, not two: `empty` is "nobody has been put here yet", `vacated` is
/// "somebody was, and the terminal closed". Both have no terminal now, and
/// only the slot tells a supervisor which one it is looking at -- one is a
/// place still to open, the other is a place to refill.
pub const Slot = enum { empty, filled, vacated };

/// One place in a task's squad.
pub const Member = struct {
    /// The label the panel and the channel show. Unique within the task;
    /// "" is only the implicit member of a task that has no squad.
    alias: []const u8,

    /// The persona key it was made from, as it was then.
    role: []const u8 = "",

    /// The terminal in the place now. Zero for `empty` and `vacated` alike.
    id: Id = nobody,
    slot: Slot = .empty,

    /// `<cli> <session id prefix>`, as `TaskLog.viaText` writes it: a
    /// terminal id does not survive a restart, a session does.
    session: []const u8 = "",
};

/// One stretch of a terminal holding a place: what #2436 adds tokens up by.
pub const Span = struct {
    alias: []const u8,
    id: Id,
    session: []const u8,
    from_ms: i64,

    /// Null while the terminal still holds the place.
    to_ms: ?i64 = null,
};

/// A seat that has been sent a task successfully (task 3499), and when.
///
/// **Bound to the holder, not to the name of the seat.** The guard that
/// makes `working` mean something checks this mark against the caller's
/// *current* place -- alias, terminal id and session -- so a seat taken by
/// a new terminal, or the same terminal cleared into a new session, does
/// not inherit an earlier "it was sent". A mark whose `session` is "" was
/// recorded before the agent had said one; `noteSession` pins it when it
/// arrives, so a later `/clear` cannot ride on it.
///
/// `alias` is "" for a task with no squad: its owner's seat has no name.
pub const Dispatch = struct {
    alias: []const u8,
    id: Id,
    session: []const u8,
    at_ms: i64,

    /// False once the place lost its holder. **A dead mark is kept in the
    /// array rather than removed**: removing it would mean resizing an
    /// allocation during a terminal's shutdown, and a `realloc` that failed
    /// there would either leak or leave the record pointing at freed
    /// strings. Nothing reads a dead mark -- `dispatchCovers` skips it and
    /// the record does not write it -- and `markDispatched` reuses it.
    live: bool = true,

    /// In-process generation for consent. Restored dispatches have no
    /// generation and cannot authorize a new Web Debugger lease.
    generation: u64 = 0,
    web_session: ?[32]u8 = null,
};

pub const Task = struct {
    id: TaskId,
    managed_revision: u64 = 0,

    /// Owned by the panel.
    group: []const u8,

    /// One line. Owned by the panel.
    title: []const u8,

    /// The task's own words: what it is, in full (task 3499). Required for
    /// a task made now, and **"" for a task from before the field existed**
    /// -- which is how a reader tells "there is no stored body" from "the
    /// body is empty", without inventing one. Owned by the panel.
    ///
    /// The line above is still the name a list draws; this is what the
    /// detail shows. Two fields rather than one derived from the other,
    /// because a title cut out of a body is a second description that can
    /// disagree with the first.
    body: []const u8 = "",

    /// What would make the work acceptable, as the supervisor wrote it
    /// (task 3499). Required for a task made now; "" for an old one.
    /// Owned by the panel.
    acceptance: []const u8 = "",

    /// The terminal that made it (task 3499). `nobody` for a task from
    /// before the field existed -- the record never kept who wrote a line,
    /// and this does not pretend it did.
    creator: Id = nobody,

    /// Other tasks this one refers to (task 3499), by number, in the same
    /// group. Optional, bounded, and **not a dependency**: nothing here
    /// drives a state or an order. Owned by the panel.
    related: []TaskId = &.{},

    /// The seats that have had a **successful** dispatch, and when
    /// (task 3499). This is what `setProgress(.working)` checks for a task
    /// that has a body: work cannot be reported as started on a task
    /// nobody was actually sent. The full attempts -- failures included --
    /// are the record's `dispatched` lines; this is only the mark the
    /// guard needs. Owned by the panel.
    dispatched: []Dispatch = &.{},

    /// The session of a task **with no squad**, as `<cli> <session id>`:
    /// what a dispatch mark is bound to when there is no `Member` to hold
    /// it (task 3499). "" until the agent says one. Owned by the panel.
    ///
    /// The guard cannot run without this. A solo task has no seat table,
    /// so without a recorded session a mark made before the agent spoke
    /// would match whatever session came next -- which is exactly the
    /// "inherited a send" case the guard exists to refuse.
    owner_session: []const u8 = "",

    /// The conclusion this task was closed on (task 3499), or "" while it
    /// is open and for a task from before the question. **On the task and
    /// not only on the closing line**: compaction replaces the old days
    /// with one `compacted` line per task, and a conclusion that lived only
    /// in the deleted history would not have been persisted at all.
    conclusion: []const u8 = "",

    /// Why a cancelled task was called off (task 3499). Same terms as
    /// `conclusion`, and for the same reason.
    cancel_reason: []const u8 = "",

    /// The terminal responsible, or `nobody`.
    ///
    /// One, not several. Two owners is no owner, and splitting a task in
    /// two costs one line.
    owner: Id = nobody,

    state: State = .open,
    progress: Progress = .queued,

    /// See `Kind`. Restored tasks that predate the field arrive as `unset`.
    kind: Kind = .unset,

    /// The squad, if there is one. Owned by the panel. **`owner` is the
    /// lead**: the one terminal whose word moves `progress`.
    members: []Member = &.{},

    /// The squad template this task's places were taken from, as its key
    /// was then (a snapshot: the template changing later does not reach
    /// back). "" for a task with no squad. Owned by the panel.
    squad: []const u8 = "",

    /// See `WorktreeState`.
    worktree: WorktreeState = .unset,

    /// Every stretch a terminal held a place, oldest first. Owned.
    spans: []Span = &.{},
};

pub const Config = struct {
    /// A title is a line, so it is bounded like one. Longer is cut rather
    /// than refused: the caller gets a short title, which is what was
    /// asked for anyway.
    max_title_bytes: usize = 160,

    /// A ceiling a caller may set. **The default is not one**, and that is
    /// the point rather than an oversight.
    ///
    /// It used to be 512, to stop a runaway supervisor filling memory with
    /// panels. What that reasoning missed is the other half of this file:
    /// `close` and `cancel` set a state and leave the row where it is,
    /// deliberately, because the panel is what somebody reads in the
    /// morning and a finished task is part of that. So the ceiling counted
    /// rows that never go away, and a panel that had done a lot of work
    /// stopped being able to record any more -- while the error told the
    /// caller to close what was finished, which is the one action that
    /// cannot help. Two decisions that were each right, and wrong together.
    ///
    /// ⚠️ The list is a single table for every group at once, so the count
    /// that ran out was not any one panel's. It ran out at 360 rows in the
    /// group that hit it.
    ///
    /// The mechanism stays because a caller with a reason can still ask for
    /// a limit, and the test below holds that path open.
    max_tasks: usize = std.math.maxInt(usize),

    /// A squad is a handful, not a crowd.
    max_members: usize = 8,
    max_alias_bytes: usize = 24,

    /// The floor the body of a **new** task must meet (task 3499): how many
    /// Unicode scalar values, after trimming. **Scalar values, not bytes**,
    /// so a Chinese sentence is measured the way a reader counts it, and
    /// not as three times its length.
    ///
    /// ⚠️ The number is a floor against a one-word body, not a measure of
    /// quality; the skill is where "background, goal, scope, delivery,
    /// limits -- not padding" is said, because no count can tell those
    /// apart.
    min_body_chars: usize = 60,

    /// A ceiling so one task cannot fill the record. The chat's own message
    /// limit (`Chat.Config.max_text_bytes`), for the same reason.
    max_body_bytes: usize = 8 * 1024,

    /// The acceptance criterion is a sentence or two, not the whole brief.
    max_acceptance_bytes: usize = 4 * 1024,

    /// A reference list, not a dependency graph.
    max_related: usize = 16,
};

pub const Error = error{
    NoSuchTask,
    TooManyTasks,

    /// Nothing but whitespace where a title should be.
    BadTitle,

    /// A kind that is not one a caller may ask for -- see `Kind.unset`.
    BadKind,

    /// A worker reaching for a task that is not its own.
    NotYours,

    /// The task is closed or cancelled, so there is nothing to move.
    NotOpen,

    /// A member of a squad that is not its lead reaching for the task's
    /// progress. The lead reports; the rest talk in the channel.
    NotLead,

    /// An empty alias, or one longer than `max_alias_bytes`.
    BadAlias,
    NoSuchMember,

    // -- task records v2 (task 3499) --

    /// The body is not valid UTF-8, or longer than `max_body_bytes`.
    BadBody,

    /// Fewer than `min_body_chars` Unicode scalar values after trimming.
    BodyTooShort,

    /// The body, trimmed, is the title, trimmed. Two fields that say the
    /// same thing are one field with extra steps, and the detail would
    /// draw the title twice.
    BodyEqualsTitle,

    /// Nothing but whitespace where an acceptance criterion should be.
    EmptyAcceptance,
    AcceptanceTooLong,

    /// A reference that is not a task in this group, is this task, is
    /// repeated, or is one of more than `max_related`.
    BadRelated,

    /// A close with no conclusion. **Required even for an old task**: the
    /// conclusion is what this close was decided on, and writing nothing
    /// would pretend it was not asked.
    EmptyConclusion,

    /// A cancellation with no reason. Required for the same kind of reason
    /// a conclusion is: a task that vanishes has to say why.
    EmptyReason,

    /// `working` on a task that carries a body, from a seat no successful
    /// dispatch ever reached. The silent state change this exists for is
    /// work reported as started that nobody was actually told to do.
    NotDispatched,

    /// The place has another terminal in it, or this terminal already
    /// holds another place in the task.
    MemberTaken,
    DuplicateAlias,
    TooManyMembers,
} || Allocator.Error;

alloc: Allocator,
config: Config,

/// In creation order, which is the order the panel reads in.
list: std.ArrayListUnmanaged(Task) = .empty,

/// The next number to hand out. Never reused: a number that came back
/// round would tie a worker's progress report to somebody else's work.
next_id: TaskId = 1,
next_dispatch_generation: u64 = 1,

pub fn init(alloc: Allocator, config: Config) Tasks {
    return .{ .alloc = alloc, .config = config };
}

pub fn deinit(self: *Tasks) void {
    for (self.list.items) |t| {
        self.alloc.free(t.group);
        self.alloc.free(t.title);
        self.freeRecord(t);
        self.freeSquad(t);
    }
    self.list.deinit(self.alloc);
    self.* = undefined;
}

/// Make a task in a group. Nobody is on it until it is assigned.
///
/// **`body` and `acceptance` are what a task made now is** (task 3499):
/// a panel that only stored a title could not answer what the work was,
/// and the supervisor's own message that carried it scrolls away. A task
/// from before the fields existed comes back through `restore` with "" and
/// does not go through here.
pub fn create(
    self: *Tasks,
    group: []const u8,
    title: []const u8,
    body: []const u8,
    acceptance: []const u8,
    kind: Kind,
    creator: Id,
    related: []const TaskId,
) Error!TaskId {
    // **Refused rather than silently filed.** `unset` means "made before
    // there was a question"; letting a caller ask for it would put new
    // tasks in with the old ones and make the one query this field is for
    // -- what predates it -- unanswerable for good.
    if (!kind.choosable()) return error.BadKind;

    const id = self.next_id;
    try self.put(id, group, title);
    // A failure from any check below leaves no half-made row: the row is
    // the thing every later check needs (the stored title, the number),
    // and a refusal must not leave it on the panel.
    errdefer {
        const gone = self.list.items[self.list.items.len - 1];
        self.list.items.len -= 1;
        self.alloc.free(gone.group);
        self.alloc.free(gone.title);
    }

    const t = &self.list.items[self.list.items.len - 1];
    const kept_body = try self.checkBody(t.title, body);
    errdefer self.alloc.free(kept_body);
    const kept_acceptance = try self.checkAcceptance(acceptance);
    errdefer self.alloc.free(kept_acceptance);
    const kept_related = try self.checkRelated(id, group, related);
    errdefer self.alloc.free(kept_related);

    t.body = kept_body;
    t.acceptance = kept_acceptance;
    t.related = kept_related;
    t.creator = creator;
    t.kind = kind;
    self.next_id = id + 1;
    return id;
}

/// A task **as the record has it from before the body existed**: no body,
/// no acceptance, no creator. For test fixtures, and nothing else.
///
/// **A production call is a compile error**, not a convention: the branch
/// is taken at compile time in every non-test build, so a caller that
/// forgets which constructor it wanted learns it from the compiler rather
/// than by putting a bodyless task on a real panel. A fixture that is
/// about something else (a filter, a page, a rename) gets the old shape
/// without pretending a v2 task was made.
pub fn createLegacy(self: *Tasks, group: []const u8, title: []const u8, kind: Kind) Error!TaskId {
    if (!builtin.is_test) @compileError("createLegacy is for test fixtures; a new task must use create and carry its body");
    if (!kind.choosable()) return error.BadKind;
    const id = self.next_id;
    try self.put(id, group, title);
    self.list.items[self.list.items.len - 1].kind = kind;
    self.next_id = id + 1;
    return id;
}

/// The body a task may be made with: trimmed, valid UTF-8, at least
/// `min_body_chars` Unicode scalar values, no longer than `max_body_bytes`,
/// and not the title said again.
fn checkBody(self: *Tasks, title: []const u8, body: []const u8) Error![]u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len > self.config.max_body_bytes) return error.BadBody;

    // Validated before it is counted: `utf8CountCodepoints` answers an
    // invalid byte with an error, and a body cut through a character is
    // exactly the shape the record's JSON writer turns into an array of
    // numbers.
    const chars = std.unicode.utf8CountCodepoints(trimmed) catch return error.BadBody;

    // Against the **stored** title, which is one line and may have been
    // cut: comparing with the caller's raw string would pass a body that
    // the panel then draws identical to the title. Asked before the floor
    // because "the title said again" is the more specific mistake.
    if (std.mem.eql(u8, trimmed, title)) return error.BodyEqualsTitle;
    if (chars < self.config.min_body_chars) return error.BodyTooShort;
    return self.alloc.dupe(u8, trimmed);
}

fn checkAcceptance(self: *Tasks, acceptance: []const u8) Error![]u8 {
    const trimmed = std.mem.trim(u8, acceptance, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyAcceptance;
    if (trimmed.len > self.config.max_acceptance_bytes) return error.AcceptanceTooLong;
    return self.alloc.dupe(u8, trimmed);
}

/// The references a task may carry: tasks of this group that exist, none
/// of them this one, no repeats, and no more than `max_related`.
fn checkRelated(
    self: *const Tasks,
    id: TaskId,
    group: []const u8,
    related: []const TaskId,
) Error![]TaskId {
    if (related.len == 0) return &.{};
    if (related.len > self.config.max_related) return error.BadRelated;

    const kept = try self.alloc.alloc(TaskId, related.len);
    errdefer self.alloc.free(kept);
    for (related, 0..) |other, i| {
        if (other == id) return error.BadRelated;
        for (related[0..i]) |seen| if (seen == other) return error.BadRelated;
        const t = self.get(other) orelse return error.BadRelated;
        if (!std.mem.eql(u8, t.group, group)) return error.BadRelated;
        kept[i] = other;
    }
    return kept;
}

/// Change a task's body (task 3499). Same rule as creation: a record that
/// can only be written at the start is one that stops being true.
pub fn setBody(self: *Tasks, id: TaskId, body: []const u8) Error!void {
    const t = try self.find(id);
    const kept = try self.checkBody(t.title, body);
    self.alloc.free(t.body);
    t.body = kept;
}

pub fn setAcceptance(self: *Tasks, id: TaskId, acceptance: []const u8) Error!void {
    const t = try self.find(id);
    const kept = try self.checkAcceptance(acceptance);
    self.alloc.free(t.acceptance);
    t.acceptance = kept;
}

pub fn setRelated(self: *Tasks, id: TaskId, related: []const TaskId) Error!void {
    const t = try self.find(id);
    const kept = try self.checkRelated(id, t.group, related);
    self.alloc.free(t.related);
    t.related = kept;
}

/// Change a task's title.
///
/// **The panel is a written record, so this leaves a trail** -- the caller
/// is `TaskLog`'s to record as `edited`, the same way assigning is. What
/// makes it worth having at all: a title that turned out to be wrong used
/// to be uncorrectable, so a sentence that had stopped being true stayed on
/// the panel misleading everybody who read it. Cancelling and re-creating
/// was the only way, and it changes the number every earlier message refers
/// to.
///
/// ⚠️ **What it cannot fix**: messages already sent quoting the old title.
/// `task_history` is where those are reconciled, and that is the cost of
/// this being editable at all.
pub fn setTitle(self: *Tasks, id: TaskId, title: []const u8) Error!void {
    const t = try self.find(id);
    const kept = try self.oneLine(title);
    errdefer self.alloc.free(kept);
    self.alloc.free(t.title);
    t.title = kept;
}

/// Change a task's kind. `unset` is refused here for the reason it is
/// refused in `create`.
pub fn setKind(self: *Tasks, id: TaskId, kind: Kind) Error!void {
    if (!kind.choosable()) return error.BadKind;
    const t = try self.find(id);
    t.kind = kind;
}

/// Say whether the task is to have a tree of its own. A tree that is `made`
/// is not unmade by saying `planned` again.
pub fn setWorktree(self: *Tasks, id: TaskId, state: WorktreeState) Error!void {
    const t = try self.find(id);
    if (t.worktree == .made and state != .made) return;
    t.worktree = state;
}

/// Put a task back with the number it already had.
///
/// For replaying the record after a restart, and for nothing else. The
/// counter is dragged past whatever comes back so the next fresh task
/// cannot land on a number the record already used.
pub fn restore(self: *Tasks, task: Task) Error!void {
    try self.put(task.id, task.group, task.title);
    const t = &self.list.items[self.list.items.len - 1];
    t.owner = task.owner;
    t.state = task.state;
    t.progress = task.progress;
    t.kind = task.kind;
    t.creator = task.creator;

    // The v2 record fields are copied here rather than left to the caller:
    // a replay that restored the title and dropped the body would come
    // back looking like a legacy task, which is the one thing the empty
    // body is supposed to mean.
    //
    // Built in locals and assigned last, so a failure part way leaves the
    // row's fields as they were rather than pointing at memory an errdefer
    // has already given back.
    const body = try self.alloc.dupe(u8, task.body);
    errdefer self.alloc.free(body);
    const acceptance = try self.alloc.dupe(u8, task.acceptance);
    errdefer self.alloc.free(acceptance);
    const related = try self.alloc.dupe(TaskId, task.related);
    errdefer self.alloc.free(related);
    const owner_session = try self.alloc.dupe(u8, task.owner_session);
    errdefer self.alloc.free(owner_session);
    const conclusion = try self.alloc.dupe(u8, task.conclusion);
    errdefer self.alloc.free(conclusion);
    const cancel_reason = try self.alloc.dupe(u8, task.cancel_reason);
    errdefer self.alloc.free(cancel_reason);
    const dispatched = try self.copyDispatched(task.dispatched);

    t.body = body;
    t.acceptance = acceptance;
    t.related = related;
    t.owner_session = owner_session;
    t.conclusion = conclusion;
    t.cancel_reason = cancel_reason;
    t.dispatched = dispatched;

    if (task.id >= self.next_id) self.next_id = task.id + 1;
}

fn copyDispatched(self: *Tasks, marks: []const Dispatch) Allocator.Error![]Dispatch {
    if (marks.len == 0) return &.{};
    const out = try self.alloc.alloc(Dispatch, marks.len);
    var made: usize = 0;
    errdefer {
        for (out[0..made]) |d| {
            self.alloc.free(d.alias);
            self.alloc.free(d.session);
        }
        self.alloc.free(out);
    }
    for (marks, 0..) |d, i| {
        const alias = try self.alloc.dupe(u8, d.alias);
        errdefer self.alloc.free(alias);
        const session = try self.alloc.dupe(u8, d.session);
        out[i] = .{ .alias = alias, .id = d.id, .session = session, .at_ms = d.at_ms, .live = d.live };
        made += 1;
    }
    return out;
}

/// The record fields a line may carry, applied to a task already on the
/// panel (task 3499). `null` is "the line says nothing about this", which
/// is every field on every line written before the field existed; `""`,
/// `nobody` and `[]` are real answers and are applied.
///
/// **No validation.** This is replay: the record is what happened, and a
/// line that would not pass `create` today -- an old task with no body, a
/// body shorter than the floor -- is still what the panel must show.
pub const Record = struct {
    body: ?[]const u8 = null,
    acceptance: ?[]const u8 = null,
    creator: ?Id = null,
    related: ?[]const TaskId = null,
    owner_session: ?[]const u8 = null,
    conclusion: ?[]const u8 = null,
    cancel_reason: ?[]const u8 = null,
    dispatched: ?[]const Dispatch = null,
};

pub fn applyRecord(self: *Tasks, id: TaskId, record: Record) Error!void {
    const t = try self.find(id);

    if (record.body) |body| {
        const kept = try self.alloc.dupe(u8, body);
        self.alloc.free(t.body);
        t.body = kept;
    }
    if (record.acceptance) |acceptance| {
        const kept = try self.alloc.dupe(u8, acceptance);
        self.alloc.free(t.acceptance);
        t.acceptance = kept;
    }
    if (record.creator) |creator| t.creator = creator;
    if (record.related) |related| {
        const kept = try self.alloc.dupe(TaskId, related);
        self.alloc.free(t.related);
        t.related = kept;
    }
    if (record.owner_session) |session| {
        const kept = try self.alloc.dupe(u8, session);
        self.alloc.free(t.owner_session);
        t.owner_session = kept;
    }
    if (record.conclusion) |conclusion| {
        const kept = try self.alloc.dupe(u8, conclusion);
        self.alloc.free(t.conclusion);
        t.conclusion = kept;
    }
    if (record.cancel_reason) |reason| {
        const kept = try self.alloc.dupe(u8, reason);
        self.alloc.free(t.cancel_reason);
        t.cancel_reason = kept;
    }
    if (record.dispatched) |marks| {
        const kept = try self.copyDispatched(marks);
        for (t.dispatched) |d| {
            self.alloc.free(d.alias);
            self.alloc.free(d.session);
        }
        self.alloc.free(t.dispatched);
        t.dispatched = kept;
    }
}

/// Record that `alias` was actually sent the task, to `by` in `session`
/// (task 3499). **Only a successful send gets here** -- a refused one is
/// a `dispatched` line in the record and nothing else.
///
/// One mark per seat: the guard needs the latest target, and the record is
/// where the attempts are kept. A mark for the same alias is replaced, so
/// a re-dispatch to a new terminal cannot leave the old one looking valid.
pub fn markDispatched(
    self: *Tasks,
    id: TaskId,
    alias: []const u8,
    by: Id,
    session: []const u8,
    at_ms: i64,
) Error!void {
    return self.markDispatchedForSession(id, alias, by, session, null, at_ms);
}

pub fn markDispatchedForSession(
    self: *Tasks,
    id: TaskId,
    alias: []const u8,
    by: Id,
    session: []const u8,
    full_session: ?[]const u8,
    at_ms: i64,
) Error!void {
    const t = try self.find(id);
    const web_session = if (full_session) |sid| sessionDigest(sid) else null;
    const kept_alias = try self.alloc.dupe(u8, alias);
    errdefer self.alloc.free(kept_alias);
    const kept_session = try self.alloc.dupe(u8, session);
    // Only a failure from here on is `realloc` growing the array; a
    // reused slot stores both and returns without an error.
    errdefer self.alloc.free(kept_session);

    const generation = self.next_dispatch_generation;
    if (generation != 0) self.next_dispatch_generation = std.math.add(u64, generation, 1) catch 0;

    const mark: Dispatch = .{
        .alias = kept_alias,
        .id = by,
        .session = kept_session,
        .at_ms = at_ms,
        .generation = generation,
        .web_session = web_session,
    };

    // One live mark per seat; a dead one is reused so churn does not grow
    // the array.
    var dead: ?*Dispatch = null;
    for (t.dispatched) |*d| {
        if (d.live) {
            if (!std.mem.eql(u8, d.alias, alias)) continue;
            self.alloc.free(d.alias);
            self.alloc.free(d.session);
            d.* = mark;
            t.managed_revision +%= 1;
            return;
        }
        if (dead == null) dead = d;
    }
    if (dead) |d| {
        self.alloc.free(d.alias);
        self.alloc.free(d.session);
        d.* = mark;
        t.managed_revision +%= 1;
        return;
    }

    const grown = try self.alloc.realloc(t.dispatched, t.dispatched.len + 1);
    t.dispatched = grown;
    grown[grown.len - 1] = mark;
    t.managed_revision +%= 1;
}

/// Match the current holder and the exact recorded dispatch, with no
/// terminal-only or resumed-session fallback. The caller separately checks
/// full CLI session identity and its connection generation.
pub fn webDispatchGeneration(t: Task, seat: []const u8, by: Id, session: []const u8, full_session: []const u8) ?u64 {
    const digest = sessionDigest(full_session) orelse return null;
    if (t.state != .open or session.len == 0 or by == nobody) return null;
    if (t.members.len == 0) {
        if (seat.len != 0 or t.owner != by or !std.mem.eql(u8, t.owner_session, session)) return null;
    } else {
        for (t.members) |m| {
            if (m.slot == .filled and m.id == by and std.mem.eql(u8, m.alias, seat) and
                std.mem.eql(u8, m.session, session)) break;
        } else return null;
    }

    for (t.dispatched) |d| {
        const recorded = d.web_session orelse continue;
        if (d.live and d.generation != 0 and d.id == by and std.mem.eql(u8, &recorded, &digest) and
            std.mem.eql(u8, d.alias, seat) and std.mem.eql(u8, d.session, session)) return d.generation;
    }
    return null;
}

fn sessionDigest(session: []const u8) ?[32]u8 {
    if (session.len == 0) return null;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(session, &digest, .{});
    return digest;
}

/// Whether a successful dispatch covers `by` **now** (task 3499).
///
/// The mark is bound to the holder, not to the seat's name: the same alias
/// filled by another terminal, or by the same terminal cleared into a new
/// session, does not inherit an earlier send. `session` is what the host
/// knows the caller's agent to be right now; the seat's recorded session
/// wins when it has one.
pub fn dispatchCovers(t: Task, by: Id, session: []const u8) bool {
    var alias: []const u8 = "";
    var cur: []const u8 = session;
    if (t.members.len == 0) {
        if (t.owner != by) return false;
        if (t.owner_session.len > 0) cur = t.owner_session;
    } else {
        var found = false;
        for (t.members) |m| {
            if (m.slot != .filled or m.id != by) continue;
            alias = m.alias;
            if (m.session.len > 0) cur = m.session;
            found = true;
            break;
        }
        if (!found) return false;
    }

    for (t.dispatched) |d| {
        if (!d.live) continue;
        if (!std.mem.eql(u8, d.alias, alias)) continue;
        // **The session is the binding when both sides have one.** That
        // is what lets the same agent come back after a restart (a new
        // terminal id, the same `--resume` session) and *not* let a
        // replacement terminal or a `/clear` inherit the send.
        if (d.session.len > 0 and cur.len > 0) {
            if (std.mem.eql(u8, d.session, cur)) return true;
            continue;
        }
        // One side never knew a session: the terminal id is all there is.
        // `noteSession` pins the "" side as soon as the session arrives,
        // so this is a door only while the session is genuinely unknown.
        if (d.id == by) return true;
    }
    return false;
}

/// Drop the mark for a place that has lost its holder (task 3499). The
/// guard would refuse it anyway -- its terminal id is not the new one --
/// but keeping a mark for an empty seat is a row in the record that says
/// somebody was sent work nobody is holding.
fn dropDispatch(_: *Tasks, t: *Task, alias: []const u8) void {
    // **No allocation, so there is no failure path.** The mark is made
    // dead in place; `dispatchCovers` skips it and `render` does not write
    // it. The strings stay owned by the task and are freed with it.
    for (t.dispatched) |*d| {
        if (d.live and std.mem.eql(u8, d.alias, alias)) d.live = false;
    }
}

/// Pin a `""`-session dispatch mark to the session its terminal has now
/// (task 3499), so a later `/clear` cannot ride on a send made before the
/// session was known. Called from `noteSession`, which is the one place a
/// place's session is filled in.
fn pinDispatchSession(self: *Tasks, t: *Task, alias: []const u8, by: Id, session: []const u8) void {
    if (session.len == 0) return;
    for (t.dispatched) |*d| {
        if (d.id != by or !std.mem.eql(u8, d.alias, alias)) continue;
        if (d.session.len != 0) continue;
        const kept = self.alloc.dupe(u8, session) catch return;
        self.alloc.free(d.session);
        d.session = kept;
    }
}

/// A title, trimmed to the one line the panel can draw, owned by the panel.
///
/// **Shared by `put` and `setTitle` rather than written twice.** A second
/// copy of "what a title is allowed to be" is how a title set one way comes
/// to differ from a title set the other, and the panel draws them the same.
fn oneLine(self: *Tasks, title: []const u8) Error![]u8 {
    const trimmed = std.mem.trim(u8, title, " \t\r\n");
    if (trimmed.len == 0) return error.BadTitle;

    // A title is one line by construction, not by asking politely: a
    // newline in it would draw as two rows in the panel and the second one
    // would look like a task with no state.
    const one_line = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len];
    const kept = utf8Cut(std.mem.trim(u8, one_line, " \t\r"), self.config.max_title_bytes);
    if (kept.len == 0) return error.BadTitle;
    return self.alloc.dupe(u8, kept);
}

fn put(self: *Tasks, id: TaskId, group: []const u8, title: []const u8) Error!void {
    if (self.list.items.len >= self.config.max_tasks) return error.TooManyTasks;

    const owned_title = try self.oneLine(title);
    errdefer self.alloc.free(owned_title);
    const owned_group = try self.alloc.dupe(u8, group);
    errdefer self.alloc.free(owned_group);

    try self.list.append(self.alloc, .{
        .id = id,
        .group = owned_group,
        .title = owned_title,
    });
}

fn find(self: *Tasks, id: TaskId) Error!*Task {
    for (self.list.items) |*t| {
        if (t.id == id) return t;
    }
    return error.NoSuchTask;
}

pub fn get(self: *const Tasks, id: TaskId) ?Task {
    for (self.list.items) |t| {
        if (t.id == id) return t;
    }
    return null;
}

/// Hand a task to a terminal. Also the way to take it back, with `nobody`.
pub fn assign(self: *Tasks, id: TaskId, owner: Id) Error!void {
    const t = try self.find(id);
    if (t.state != .open) return error.NotOpen;
    t.owner = owner;
    t.managed_revision +%= 1;
}

/// The supervisor has checked the work and is done with it.
///
/// **The conclusion is required, including for a task from before there
/// were conclusions** (task 3499): the question the supervisor answered
/// this time is the one thing the record cannot derive, and an old task
/// is closed on today's check like any other. Nothing here fabricates a
/// `created` or a `dispatched` line for it.
pub fn close(self: *Tasks, id: TaskId, conclusion: []const u8) Error!void {
    const t = try self.find(id);
    if (std.mem.trim(u8, conclusion, " \t\r\n").len == 0) return error.EmptyConclusion;
    const kept = try self.alloc.dupe(u8, conclusion);
    self.alloc.free(t.conclusion);
    t.conclusion = kept;
    t.state = .closed;
    t.managed_revision +%= 1;
}

/// Called off. **The worker must already have been told.**
///
/// Nothing here can enforce that, which is why it is written here: the
/// host tells the worker and only then calls this, and a cancellation the
/// worker was not told about is the silent state change this whole
/// repository has shipped three times already.
///
/// A reason is required (task 3499); it is the supervisor's word for why,
/// and the record's `cancelled` line carries it.
pub fn cancel(self: *Tasks, id: TaskId, reason: []const u8) Error!void {
    const t = try self.find(id);
    if (std.mem.trim(u8, reason, " \t\r\n").len == 0) return error.EmptyReason;
    const kept = try self.alloc.dupe(u8, reason);
    self.alloc.free(t.cancel_reason);
    t.cancel_reason = kept;
    t.state = .cancelled;
    t.managed_revision +%= 1;
}

/// A worker moving its own task along.
///
/// Refused for somebody else's, and refused once the task is shut: a
/// progress report on a cancelled task is the worker saying it did not get
/// the message, and answering `ok` would be the second half of the same
/// mistake.
///
/// **`working` on a task that carries a body needs a real dispatch**
/// (task 3499). The panel's whole point is that it says what was handed
/// out; a task reported as started that nobody was sent is the panel
/// making something up. The mark is checked against the caller's current
/// place, not the seat's name, so a replacement terminal or a new session
/// does not inherit an earlier send. A task from before the body existed
/// is exempt: there is nothing to have dispatched.
///
/// `session` is the caller's agent session as the host knows it now, or
/// "" when it has none; the seat's own recorded session wins over it.
pub fn setProgress(
    self: *Tasks,
    id: TaskId,
    by: Id,
    progress: Progress,
    reason: []const u8,
    session: []const u8,
) Error!void {
    const t = try self.find(id);
    if (t.owner != by) {
        // **In a squad the progress is the lead's alone.** A member who is
        // not the lead is told so, and told where to say it instead; a
        // terminal that is not in the squad is simply not on the task.
        for (t.members) |m| {
            if (m.slot == .filled and m.id == by) return error.NotLead;
        }
        return error.NotYours;
    }
    if (t.state != .open) return error.NotOpen;
    if (progress == .blocked and std.mem.trim(u8, reason, " \t\r\n").len == 0)
        return error.EmptyReason;
    if (progress == .working and t.body.len > 0 and !dispatchCovers(t.*, by, session))
        return error.NotDispatched;
    t.progress = progress;
}

/// Put a progress word back from the record (replay only). **No guard:
/// the record is what happened**, including a `working` line written
/// before this build had a dispatch rule at all.
pub fn setProgressRecord(self: *Tasks, id: TaskId, progress: Progress) Error!void {
    const t = try self.find(id);
    t.progress = progress;
}

/// Put a state back from the record (replay only). The conclusion and the
/// cancellation reason are the record's `closed`/`cancelled` lines, not a
/// field here; this only restores which one it was.
pub fn setStateRecord(self: *Tasks, id: TaskId, state: State) Error!void {
    const t = try self.find(id);
    t.state = state;
    t.managed_revision +%= 1;
}

/// Forget a terminal's ownership everywhere, because it closed.
///
/// The tasks stay. What was being worked on last night is exactly what the
/// morning wants to see, and a task whose owner has gone is a task that
/// needs somebody -- which is visible only if it is still there.
///
/// `at_ms` is when, wall-clock: the places the terminal held become
/// `vacated`, its stretch ends then, and if it was the lead the task has no
/// owner. The task itself stays open. **Said by the caller**, not read from
/// a clock held here: nothing in the app ever set one, and every stretch
/// ended at zero.
///
/// **Writes nothing to the record** -- hence the name (task 2494). A
/// terminal the person closes goes through `App.taskTerminalGone`, which
/// says each place `left`; a call to this from `Surface.deinit` would leave
/// a restart replaying the places as filled, and no test can see that call.
pub fn forgetWithoutRecord(self: *Tasks, id: Id, at_ms: i64) void {
    for (self.list.items) |*t| {
        if (t.owner == id) {
            t.owner = nobody;
            t.managed_revision +%= 1;
            self.dropDispatch(t, "");
        }
        for (t.members) |*m| {
            if (m.slot == .filled and m.id == id) {
                m.slot = .vacated;
                m.id = nobody;
                t.managed_revision +%= 1;
                self.dropDispatch(t, m.alias);
            }
        }
        closeStale(t, at_ms);
    }
}

/// A place given up without its holder being asked: whose, for the record
/// that has to say it left.
pub const Gone = struct { task: TaskId, alias: []const u8, id: Id };

/// `forget`, saying which places it emptied (task 2494). The terminal was
/// closed by its person, so the record has to say each place `left` -- or
/// a restart replays the place as filled, pointing at a terminal that is
/// not there. The aliases are the task's own strings.
pub fn forgetGone(
    self: *Tasks,
    alloc: Allocator,
    id: Id,
    at_ms: i64,
    gone: *std.ArrayListUnmanaged(Gone),
) Allocator.Error!void {
    for (self.list.items) |t| {
        for (t.members) |m| {
            if (m.slot == .filled and m.id == id) try gone.append(alloc, .{ .task = t.id, .alias = m.alias, .id = id });
        }
    }
    self.forgetWithoutRecord(id, at_ms);
}

// -- the squad --------------------------------------------------------------

/// The record fields `Task` gained in v2. Freed beside the squad, because
/// both are owned by the panel and neither is a small fixed array.
fn freeRecord(self: *Tasks, t: Task) void {
    self.alloc.free(t.body);
    self.alloc.free(t.acceptance);
    self.alloc.free(t.related);
    self.alloc.free(t.owner_session);
    self.alloc.free(t.conclusion);
    self.alloc.free(t.cancel_reason);
    for (t.dispatched) |d| {
        self.alloc.free(d.alias);
        self.alloc.free(d.session);
    }
    self.alloc.free(t.dispatched);
}

fn freeSquad(self: *Tasks, t: Task) void {
    self.alloc.free(t.squad);
    for (t.members) |m| {
        self.alloc.free(m.alias);
        self.alloc.free(m.role);
        self.alloc.free(m.session);
    }
    self.alloc.free(t.members);
    for (t.spans) |sp| {
        self.alloc.free(sp.alias);
        self.alloc.free(sp.session);
    }
    self.alloc.free(t.spans);
}

fn memberIndex(t: *const Task, alias: []const u8) ?usize {
    for (t.members, 0..) |m, i| {
        if (std.mem.eql(u8, m.alias, alias)) return i;
    }
    return null;
}

/// Say which template the task's squad is from.
pub fn setSquad(self: *Tasks, id: TaskId, key: []const u8) Error!void {
    const t = try self.find(id);
    const owned = try self.alloc.dupe(u8, key);
    self.alloc.free(t.squad);
    t.squad = owned;
    t.managed_revision +%= 1;
}

/// Put a new place in the task's squad, with nobody in it.
pub fn addSlot(self: *Tasks, id: TaskId, alias: []const u8, role: []const u8) Error!void {
    const t = try self.find(id);
    if (t.state != .open) return error.NotOpen;
    _ = try self.newMember(t, alias, role);
}

fn newMember(self: *Tasks, t: *Task, alias: []const u8, role: []const u8) Error!usize {
    if (alias.len == 0 or alias.len > self.config.max_alias_bytes) return error.BadAlias;
    if (memberIndex(t, alias) != null) return error.DuplicateAlias;
    if (t.members.len >= self.config.max_members) return error.TooManyMembers;

    const a = try self.alloc.dupe(u8, alias);
    errdefer self.alloc.free(a);
    const r = try self.alloc.dupe(u8, role);
    errdefer self.alloc.free(r);
    const grown = try self.alloc.realloc(t.members, t.members.len + 1);
    t.members = grown;
    t.managed_revision +%= 1;
    grown[grown.len - 1] = .{ .alias = a, .role = r };
    return grown.len - 1;
}

/// A terminal takes a place (making it if the alias is new). `lead` also
/// makes it the task's owner. Taking the place it already holds is a no-op.
pub fn join(
    self: *Tasks,
    id: TaskId,
    alias: []const u8,
    role: []const u8,
    by: Id,
    session: []const u8,
    at_ms: i64,
    lead: bool,
) Error!void {
    const t = try self.find(id);
    if (t.state != .open) return error.NotOpen;
    if (by == nobody) return error.NoSuchMember;

    const idx = memberIndex(t, alias) orelse try self.newMember(t, alias, role);
    for (t.members, 0..) |m, i| {
        if (m.slot == .filled and m.id == by and i != idx) return error.MemberTaken;
    }
    const m = &t.members[idx];
    if (m.slot == .filled and m.id != by) return error.MemberTaken;

    const sess = try self.alloc.dupe(u8, session);
    self.alloc.free(m.session);
    m.session = sess;
    m.id = by;
    m.slot = .filled;
    self.pinDispatchSession(t, m.alias, by, session);
    if (lead) t.owner = by;
    t.managed_revision +%= 1;
    try self.reconcile(t, at_ms);
}

/// A snapshot held by the App while Swift publishes. Ordinary readers and
/// accounting continue to see the old seat and owner until confirmation.
pub const ManagedSeatReservation = struct {
    task: TaskId,
    alias: []const u8,
    terminal: Id,
    lead: bool,
    revision: u64,
    previous_id: Id,
    previous_slot: Slot,
};

pub fn reserveManagedSeat(
    self: *Tasks,
    task: TaskId,
    alias: []const u8,
    terminal: Id,
    lead: bool,
) Error!ManagedSeatReservation {
    const t = try self.find(task);
    if (t.state != .open) return error.NotOpen;
    if (terminal == nobody) return error.NoSuchMember;
    const idx = memberIndex(t, alias) orelse return error.NoSuchMember;
    for (t.members) |m| {
        if (m.slot == .filled and m.id == terminal) return error.MemberTaken;
    }
    return .{
        .task = task,
        .alias = alias,
        .terminal = terminal,
        .lead = lead,
        .revision = t.managed_revision,
        .previous_id = t.members[idx].id,
        .previous_slot = t.members[idx].slot,
    };
}

pub const ManagedSeatCommit = struct {
    task: *Task,
    index: usize,
    spans: []Span,

    /// The earlier spans' strings still belong to the live task.
    pub fn discard(self: ManagedSeatCommit, alloc: Allocator) void {
        alloc.free(self.spans[self.spans.len - 1].alias);
        alloc.free(self.spans);
    }
};

/// This and applyManagedSeatCommit run on the same App stack without
/// callbacks. All allocations happen before modifying the live task.
pub fn prepareManagedSeatCommit(self: *Tasks, reserve: ManagedSeatReservation, at_ms: i64) Error!ManagedSeatCommit {
    const t = try self.find(reserve.task);
    if (t.state != .open) return error.NotOpen;
    if (t.managed_revision != reserve.revision) return error.MemberTaken;
    const idx = memberIndex(t, reserve.alias) orelse return error.NoSuchMember;
    const m = t.members[idx];
    if (m.id != reserve.previous_id or m.slot != reserve.previous_slot) return error.MemberTaken;
    const next_spans = try self.alloc.alloc(Span, t.spans.len + 1);
    errdefer self.alloc.free(next_spans);
    @memcpy(next_spans[0..t.spans.len], t.spans);
    next_spans[t.spans.len] = .{
        .alias = try self.alloc.dupe(u8, m.alias),
        .id = reserve.terminal,
        .session = "",
        .from_ms = at_ms,
    };
    return .{ .task = t, .index = idx, .spans = next_spans };
}

pub fn applyManagedSeatCommit(self: *Tasks, reserve: ManagedSeatReservation, ready: ManagedSeatCommit) void {
    const t = ready.task;
    const member = &t.members[ready.index];
    self.alloc.free(member.session);
    member.session = "";
    member.id = reserve.terminal;
    member.slot = .filled;
    if (reserve.lead) {
        t.owner = reserve.terminal;
    } else if (reserve.previous_slot == .filled and t.owner == reserve.previous_id) {
        t.owner = nobody;
    }
    if (reserve.previous_slot == .filled) {
        self.dropDispatch(t, reserve.alias);
        const at_ms = ready.spans[ready.spans.len - 1].from_ms;
        for (ready.spans) |*span| {
            if (span.to_ms == null and span.id == reserve.previous_id and
                std.mem.eql(u8, span.alias, reserve.alias)) span.to_ms = at_ms;
        }
    }
    self.alloc.free(t.spans);
    t.spans = ready.spans;
    t.managed_revision +%= 1;
}

/// A member leaves while its terminal lives on. The place is `vacated`; if
/// it was the lead, the task has no owner.
pub fn leave(self: *Tasks, id: TaskId, alias: []const u8, at_ms: i64) Error!void {
    const t = try self.find(id);
    const idx = memberIndex(t, alias) orelse return error.NoSuchMember;
    const m = &t.members[idx];
    if (m.slot != .filled) return;
    if (t.owner == m.id) t.owner = nobody;
    m.slot = .vacated;
    m.id = nobody;
    t.managed_revision +%= 1;
    self.dropDispatch(t, alias);
    closeStale(t, at_ms);
}

/// Replace the squad with what a record line says (replay only). Spans are
/// not touched: `reconcile` brings them into line.
pub fn setMembers(self: *Tasks, id: TaskId, members: []const Member, at_ms: i64) Error!void {
    const t = try self.find(id);
    const fresh = try self.alloc.alloc(Member, members.len);
    var made: usize = 0;
    errdefer {
        for (fresh[0..made]) |m| {
            self.alloc.free(m.alias);
            self.alloc.free(m.role);
            self.alloc.free(m.session);
        }
        self.alloc.free(fresh);
    }
    for (members) |m| {
        const a = try self.alloc.dupe(u8, m.alias);
        errdefer self.alloc.free(a);
        const r = try self.alloc.dupe(u8, m.role);
        errdefer self.alloc.free(r);
        fresh[made] = .{ .alias = a, .role = r, .id = m.id, .slot = m.slot, .session = try self.alloc.dupe(u8, m.session) };
        made += 1;
    }
    for (t.members) |m| {
        self.alloc.free(m.alias);
        self.alloc.free(m.role);
        self.alloc.free(m.session);
    }
    self.alloc.free(t.members);
    t.members = fresh;
    t.managed_revision +%= 1;
    _ = try self.syncSessions(t, at_ms);
    closeStale(t, at_ms);
    try self.reconcile(t, at_ms);
}

/// A terminal's agent has said its session (task 2470). A place is taken
/// the moment `+launch` is typed, before the agent exists, so `join` wrote
/// "" for it and for its stretch; this is where that is filled in, and the
/// reclaim of a session after a restart goes through it too.
///
/// `session` is `<cli> <session id prefix>`, as `join` takes it. **The
/// rule for a session that changes in the same terminal** (`/clear`,
/// `/new`): the open stretch is ended at `at_ms` and a new one opened,
/// because a stretch carries one session and #2436 adds tokens up by it;
/// one stretch holding two would hand the second session's tokens to the
/// first. A stretch whose session is still "" is not that case: nothing
/// was attributed to it, so it is filled in place.
///
/// Only the open tasks, and only the places `who` holds: a terminal that
/// is in no squad changes nothing. The ids moved are added to `changed`,
/// in panel order, for the caller to write down.
pub fn noteSession(
    self: *Tasks,
    alloc: Allocator,
    who: Id,
    session: []const u8,
    at_ms: i64,
    changed: *std.ArrayListUnmanaged(TaskId),
) Allocator.Error!void {
    if (who == nobody or session.len == 0) return;
    for (self.list.items) |*t| {
        if (t.state != .open) continue;
        var hit = false;
        for (t.members) |*m| {
            if (m.slot != .filled or m.id != who) continue;
            if (std.mem.eql(u8, m.session, session)) continue;
            const sess = try self.alloc.dupe(u8, session);
            self.alloc.free(m.session);
            m.session = sess;
            t.managed_revision +%= 1;
            // A dispatch made before the agent spoke is pinned to the
            // session it turned out to have, so a later `/clear` cannot
            // ride on it (task 3499).
            self.pinDispatchSession(t, m.alias, m.id, session);
            hit = true;
        }
        // A task with no squad: the owner is its only place, and its
        // session is what a `working` here is checked against.
        if (t.members.len == 0 and t.owner == who and !std.mem.eql(u8, t.owner_session, session)) {
            const sess = try self.alloc.dupe(u8, session);
            self.alloc.free(t.owner_session);
            t.owner_session = sess;
            self.pinDispatchSession(t, "", who, session);
            hit = true;
        }
        if (!hit) continue;
        _ = try self.syncSessions(t, at_ms);
        try self.reconcile(t, at_ms);
        try changed.append(alloc, t.id);
    }
}

/// Bring each filled place's open stretch to the place's session: fill a
/// "" one in, end one that holds another session (`reconcile` opens its
/// successor). **Replay calls this too**, so the two cannot disagree.
fn syncSessions(self: *Tasks, t: *Task, at_ms: i64) Allocator.Error!bool {
    var changed = false;
    for (t.members) |m| {
        if (m.slot != .filled or m.session.len == 0) continue;
        for (t.spans) |*sp| {
            if (sp.to_ms != null or sp.id != m.id or !std.mem.eql(u8, sp.alias, m.alias)) continue;
            if (std.mem.eql(u8, sp.session, m.session)) continue;
            if (sp.session.len == 0) {
                const sess = try self.alloc.dupe(u8, m.session);
                self.alloc.free(sp.session);
                sp.session = sess;
            } else {
                sp.to_ms = at_ms;
            }
            changed = true;
        }
    }
    return changed;
}

fn holds(t: *const Task, sp: Span) bool {
    for (t.members) |m| {
        if (m.slot == .filled and m.id == sp.id and std.mem.eql(u8, m.alias, sp.alias)) return true;
    }
    return false;
}

/// End every stretch whose terminal no longer holds that place.
fn closeStale(t: *Task, at_ms: i64) void {
    for (t.spans) |*sp| {
        if (sp.to_ms == null and !holds(t, sp.*)) sp.to_ms = at_ms;
    }
}

/// Open a stretch for every filled place that has none. **The same call
/// serves a live `join` and a replayed line**, so the two cannot disagree
/// about what a stretch is.
fn reconcile(self: *Tasks, t: *Task, at_ms: i64) Allocator.Error!void {
    for (t.members) |m| {
        if (m.slot != .filled) continue;
        var open = false;
        for (t.spans) |sp| {
            if (sp.to_ms == null and sp.id == m.id and std.mem.eql(u8, sp.alias, m.alias)) open = true;
        }
        if (open) continue;
        const a = try self.alloc.dupe(u8, m.alias);
        errdefer self.alloc.free(a);
        const sess = try self.alloc.dupe(u8, m.session);
        errdefer self.alloc.free(sess);
        const grown = try self.alloc.realloc(t.spans, t.spans.len + 1);
        t.spans = grown;
        grown[grown.len - 1] = .{ .alias = a, .id = m.id, .session = sess, .from_ms = at_ms };
    }
}

/// A task's places. **A task with no squad reads as one place with no
/// alias** -- its owner -- without anything being written back.
pub fn membersOf(alloc: Allocator, t: Task) Allocator.Error![]const Member {
    if (t.members.len > 0) return alloc.dupe(Member, t.members);
    const one = try alloc.alloc(Member, 1);
    one[0] = .{
        .alias = "",
        .id = t.owner,
        .slot = if (t.owner == nobody) .empty else .filled,
    };
    return one;
}

/// Who held which place, and when: `to_ms` null while they still do. The
/// strings are the task's own; only the slice is the caller's.
pub fn spans(alloc: Allocator, t: Task) Allocator.Error![]const Span {
    return alloc.dupe(Span, t.spans);
}

/// Every open task `from` has, handed to `to` (task 1978): the terminal
/// came back after a restart as the same agent session under a new id.
/// Closed and cancelled ones keep the owner they were finished under.
/// The ids moved are added to `moved`, in panel order.
pub fn reown(
    self: *Tasks,
    alloc: Allocator,
    from: Id,
    to: Id,
    via: []const u8,
    at_ms: i64,
    moved: *std.ArrayListUnmanaged(TaskId),
    gone: *std.ArrayListUnmanaged(Gone),
) Allocator.Error!void {
    if (from == nobody or from == to) return;
    for (self.list.items) |*t| {
        if (t.state != .open) continue;
        // A place in a squad goes back to the same alias: the terminal that
        // held it is the same agent session, under a new id (squads S4).
        // **Only if it was this session's** (task 2494): a place whose
        // session is another one is not this agent's, and its terminal is
        // gone, so it is emptied rather than left pointing at it. A place
        // that never heard its session ("") is taken on the terminal's word.
        var held = false;
        var lost_lead = false;
        for (t.members) |*m| {
            if (m.slot != .filled or m.id != from) continue;
            if (m.session.len == 0 or std.mem.eql(u8, m.session, via)) {
                m.id = to;
                t.managed_revision +%= 1;
                held = true;
            } else {
                try gone.append(alloc, .{ .task = t.id, .alias = m.alias, .id = from });
                m.slot = .vacated;
                m.id = nobody;
                t.managed_revision +%= 1;
                self.dropDispatch(t, m.alias);
                if (t.owner == from) lost_lead = true;
            }
        }
        if (lost_lead) t.owner = nobody;
        if (t.owner == from) {
            t.owner = to;
            t.managed_revision +%= 1;
            held = true;
        }
        if (!held and !lost_lead) continue;
        if (held) try moved.append(alloc, t.id);
        closeStale(t, at_ms);
        try self.reconcile(t, at_ms);
    }
}

/// How many of a group's tasks are still open: what deleting the group
/// would take with it that nobody has finished (task 1659).
pub fn openInGroup(self: *const Tasks, group: []const u8) usize {
    var n: usize = 0;
    for (self.list.items) |t| {
        if (t.state == .open and std.mem.eql(u8, t.group, group)) n += 1;
    }
    return n;
}

/// Drop a group's tasks, because the group is gone.
pub fn forgetGroup(self: *Tasks, group: []const u8) void {
    var i: usize = 0;
    while (i < self.list.items.len) {
        if (std.mem.eql(u8, self.list.items[i].group, group)) {
            const t = self.list.orderedRemove(i);
            self.alloc.free(t.group);
            self.alloc.free(t.title);
            self.freeRecord(t);
            self.freeSquad(t);
            continue;
        }
        i += 1;
    }
}

/// File a group's tasks under a new name. Task ids, titles, owners and
/// states are untouched: it is the same panel, under another heading.
///
/// All or nothing. The new names are allocated before the first old one is
/// let go, so running out of memory leaves every task where it was.
pub fn renameGroup(self: *Tasks, old: []const u8, new: []const u8) Allocator.Error!void {
    var fresh: std.ArrayListUnmanaged([]u8) = .empty;
    defer fresh.deinit(self.alloc);
    errdefer for (fresh.items) |g| self.alloc.free(g);

    for (self.list.items) |t| {
        if (!std.mem.eql(u8, t.group, old)) continue;
        const g = try self.alloc.dupe(u8, new);
        errdefer self.alloc.free(g);
        try fresh.append(self.alloc, g);
    }

    var next: usize = 0;
    for (self.list.items) |*t| {
        if (!std.mem.eql(u8, t.group, old)) continue;
        self.alloc.free(t.group);
        t.group = fresh.items[next];
        t.managed_revision +%= 1;
        next += 1;
    }
}

// -- the two views, which are two functions on purpose ----------------------
//
// The person at the keyboard and a worker are not asking the same question,
// and one filter with a flag through it would make them look as though they
// were. The user is looking back over a night: closed and cancelled work is
// most of what they want to see, because that is the record of what
// happened. A worker is looking at what it is meant to be doing right now:
// anything closed, cancelled, or somebody else's is not merely irrelevant
// to it, it is the noise this whole panel exists to remove.

/// Everything in a group, in the order it was made. What the panel draws,
/// and what a supervisor checking the night's work reads.
pub fn inGroup(
    self: *const Tasks,
    alloc: Allocator,
    group: []const u8,
) Allocator.Error![]const Task {
    var out: std.ArrayListUnmanaged(Task) = .empty;
    errdefer out.deinit(alloc);

    for (self.list.items) |t| {
        if (!std.mem.eql(u8, t.group, group)) continue;
        try out.append(alloc, t);
    }
    return out.toOwnedSlice(alloc);
}

/// What one worker is meant to be doing: its own, still open.
pub fn forWorker(
    self: *const Tasks,
    alloc: Allocator,
    group: []const u8,
    owner: Id,
) Allocator.Error![]const Task {
    var out: std.ArrayListUnmanaged(Task) = .empty;
    errdefer out.deinit(alloc);

    // Never `nobody`: an unassigned task is not "everybody's", and a
    // worker asking with no id must not be handed the unclaimed pile.
    if (owner == nobody) return out.toOwnedSlice(alloc);

    for (self.list.items) |t| {
        if (!std.mem.eql(u8, t.group, group)) continue;
        if (t.owner != owner) continue;
        if (t.state != .open) continue;
        try out.append(alloc, t);
    }
    return out.toOwnedSlice(alloc);
}

/// What to keep, and how much of it.
///
/// This is a filter over one of the two views above, **not a way to choose
/// between them**. A worker asking for closed work is asking a question the
/// worker view exists to refuse, so the filter runs after the view has
/// already decided what that caller may see.
///
/// The shape is `ChatLog.Filter`'s, deliberately: `limit`, a cursor, and a
/// substring. That one was written when paging a night back one screen at a
/// time turned out to be the wrong shape for finding a single line, and a
/// panel is the same problem with different rows.
pub const Page = struct {
    /// 0 means "no limit", which is what the old callers get by passing
    /// nothing at all.
    limit: usize = 0,

    /// Walk from just before this id, newest first. 0 starts at the newest.
    /// The caller gets it from the last row of the page it just read.
    before: TaskId = 0,

    /// `null` keeps every state. A worker's view has already dropped
    /// everything but `.open`, so asking for another one there yields
    /// nothing rather than reaching past the view.
    state: ?State = null,

    /// `nobody` keeps every owner -- including unassigned rows, which are
    /// not "everybody's" but are part of what a supervisor is looking at.
    owner: Id = nobody,

    /// A substring of the title. ASCII case is ignored; anything else is
    /// compared as written, which is the only thing that can be said about
    /// case without knowing the language.
    match: []const u8 = "",

    fn admits(self: Page, t: Task) bool {
        if (self.state) |want| if (t.state != want) return false;
        if (self.owner != nobody and t.owner != self.owner) return false;
        if (self.match.len == 0) return true;
        return std.ascii.indexOfIgnoreCase(t.title, self.match) != null;
    }
};

/// A window of a panel, newest first, and whether the walk stopped early.
pub const Window = struct {
    tasks: []const Task,

    /// True when the walk ran out of room rather than out of rows.
    ///
    /// **This is about the walk, not about the page being full.** A page
    /// that came back short because the list ended has to say so, or the
    /// caller asks once more and is answered with nothing.
    more: bool,
};

/// Newest first, because that is what a caller almost always wants.
///
/// A default nobody has to learn is worth more than a second tool: making
/// "the most recent ones" the thing you get for asking plainly means the
/// common case needs no parameters, and the rarer walk backwards is the one
/// that costs a cursor.
pub fn page(
    self: *const Tasks,
    alloc: Allocator,
    group: []const u8,
    p: Page,
) Allocator.Error!Window {
    return self.walk(alloc, group, nobody, false, p);
}

/// How many of `group`'s tasks a worker has reported `done` and no
/// supervisor has closed yet.
///
/// **Counted over the whole group, never through a `Page`.** `task_list`
/// narrows what the caller reads, and this one number says "there is work
/// waiting on you" -- so it must not go to zero the moment the caller
/// narrows to `state=open` or a `match`, which is exactly when it is worth
/// knowing. A page is a way of looking at the panel; this is a fact about
/// it.
pub fn countDoneUnclosed(self: *const Tasks, group: []const u8) usize {
    var n: usize = 0;
    for (self.list.items) |t| {
        if (!std.mem.eql(u8, t.group, group)) continue;
        if (t.state != .open) continue;
        if (t.progress != .done) continue;
        n += 1;
    }
    return n;
}

/// The worker's view, paged. Still only its own, still only open.
pub fn pageForWorker(
    self: *const Tasks,
    alloc: Allocator,
    group: []const u8,
    owner: Id,
    p: Page,
) Allocator.Error!Window {
    return self.walk(alloc, group, owner, true, p);
}

fn walk(
    self: *const Tasks,
    alloc: Allocator,
    group: []const u8,
    only_owner: Id,
    open_only: bool,
    p: Page,
) Allocator.Error!Window {
    var out: std.ArrayListUnmanaged(Task) = .empty;
    errdefer out.deinit(alloc);

    // The worker view never hands out the unclaimed pile -- see `forWorker`.
    if (open_only and only_owner == nobody) {
        return .{ .tasks = try out.toOwnedSlice(alloc), .more = false };
    }

    var seen_cursor = p.before == 0;
    var i = self.list.items.len;
    while (i > 0) {
        i -= 1;
        const t = self.list.items[i];

        if (!std.mem.eql(u8, t.group, group)) continue;
        if (only_owner != nobody and t.owner != only_owner) continue;
        if (open_only and t.state != .open) continue;

        // The cursor is found on the same walk that skips past it, so a row
        // that the view or the filter would have hidden can still be the
        // one a caller paged from.
        if (!seen_cursor) {
            if (t.id == p.before) seen_cursor = true;
            continue;
        }

        if (!p.admits(t)) continue;

        if (p.limit != 0 and out.items.len == p.limit) {
            return .{ .tasks = try out.toOwnedSlice(alloc), .more = true };
        }
        try out.append(alloc, t);
    }
    return .{ .tasks = try out.toOwnedSlice(alloc), .more = false };
}

/// `text` cut to at most `limit` bytes without splitting a character.
///
/// The same reasoning as `Chat.utf8Cut`, and for the same consequence: the
/// JSON writer answers invalid UTF-8 with an array of numbers, so a title
/// cut through the middle of a Chinese character comes back to the reader
/// as a list of byte values instead of a string.
fn utf8Cut(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var i = limit;
    while (i > 0 and text[i] & 0xC0 == 0x80) i -= 1;
    return text[0..i];
}

// -- tests ------------------------------------------------------------------

const testing = std.testing;

const worker_a: Id = 0x2222;
const worker_b: Id = 0x3333;

fn testTasks() Tasks {
    return .init(testing.allocator, .{});
}

/// A body that clears the 60-scalar-value floor, for the tests that are
/// about something else. **The v2 rules have their own tests below**, which
/// call `create`/`setProgress` directly rather than through these helpers.
const filler_body = "A body written for a test, long enough to clear the sixty character floor with room to spare.";

fn mk(t: *Tasks, group: []const u8, title: []const u8, kind: Kind) Error!TaskId {
    return t.create(group, title, filler_body, "the tests pass", kind, 0x1111, &.{});
}

fn closeTest(t: *Tasks, id: TaskId) Error!void {
    return t.close(id, "checked in the test");
}

fn cancelTest(t: *Tasks, id: TaskId) Error!void {
    return t.cancel(id, "called off in the test");
}

/// The old three-argument shape, for tests about ownership and state.
/// `working` is marked as dispatched for the caller first, so these tests
/// still reach the rule they are about; the dispatch guard is checked by
/// its own tests with a body-bearing task.
fn setProgressTest(t: *Tasks, id: TaskId, by: Id, progress: Progress) Error!void {
    if (progress == .working) {
        if (t.get(id)) |task| {
            var alias: []const u8 = "";
            for (task.members) |m| {
                if (m.slot == .filled and m.id == by) alias = m.alias;
            }
            t.markDispatched(id, alias, by, "", 0) catch {};
        }
    }
    const reason = if (progress == .blocked) "stuck in the test" else "";
    return t.setProgress(id, by, progress, reason, "");
}

test "a task starts open, unassigned and queued" {
    var t = testTasks();
    defer t.deinit();

    const id = try mk(&t, "build", "get the core building again", .bug);
    const got = t.get(id).?;
    try testing.expectEqual(State.open, got.state);
    try testing.expectEqual(Progress.queued, got.progress);
    try testing.expectEqual(nobody, got.owner);
    try testing.expectEqualStrings("build", got.group);
}

test "numbers are never reused" {
    var t = testTasks();
    defer t.deinit();

    const first = try mk(&t, "build", "one", .research);
    try closeTest(&t, first);
    const second = try mk(&t, "build", "two", .other);
    try testing.expect(second != first);
}

test "a title is one line and bounded" {
    var t = testTasks();
    defer t.deinit();

    try testing.expectError(error.BadTitle, mk(&t, "build", "   \n  ", .feature));

    const id = try mk(&t, "build", "the headline\nand a paragraph nobody asked for", .bug);
    try testing.expectEqualStrings("the headline", t.get(id).?.title);

    var long: [400]u8 = @splat('x');
    const wide = try mk(&t, "build", &long, .other);
    try testing.expect(t.get(wide).?.title.len <= 160);
}

test "a title is not cut through the middle of a character" {
    var t: Tasks = .init(testing.allocator, .{ .max_title_bytes = 4 });
    defer t.deinit();

    const id = try mk(&t, "build", "日日", .research);
    // Three bytes each: one whole character fits, and the second must not
    // be handed over in pieces.
    try testing.expectEqualStrings("日", t.get(id).?.title);
}

test "a worker may move its own task and nobody else's" {
    var t = testTasks();
    defer t.deinit();

    const id = try mk(&t, "build", "one", .other);
    try t.assign(id, worker_a);

    try setProgressTest(&t, id, worker_a, .working);
    try testing.expectEqual(Progress.working, t.get(id).?.progress);

    try testing.expectError(error.NotYours, setProgressTest(&t, id, worker_b, .done));
    try testing.expectEqual(Progress.working, t.get(id).?.progress);
}

test "progress on a task that is over is refused" {
    var t = testTasks();
    defer t.deinit();

    const id = try mk(&t, "build", "one", .feature);
    try t.assign(id, worker_a);
    try cancelTest(&t, id);

    // The worker still thinks it is working, which is precisely the state
    // an `ok` here would confirm for it.
    try testing.expectError(error.NotOpen, setProgressTest(&t, id, worker_a, .working));
}

test "a worker sees its own open tasks and nothing else" {
    var t = testTasks();
    defer t.deinit();

    const mine = try mk(&t, "build", "mine", .bug);
    try t.assign(mine, worker_a);

    const theirs = try mk(&t, "build", "theirs", .research);
    try t.assign(theirs, worker_b);

    const shut = try mk(&t, "build", "shut", .other);
    try t.assign(shut, worker_a);
    try closeTest(&t, shut);

    const called_off = try mk(&t, "build", "called off", .feature);
    try t.assign(called_off, worker_a);
    try cancelTest(&t, called_off);

    _ = try mk(&t, "build", "unclaimed", .bug);

    const seen = try t.forWorker(testing.allocator, "build", worker_a);
    defer testing.allocator.free(seen);

    try testing.expectEqual(@as(usize, 1), seen.len);
    try testing.expectEqual(mine, seen[0].id);
}

test "the panel keeps what a worker is spared" {
    // The two filters disagreeing is the point of there being two.
    var t = testTasks();
    defer t.deinit();

    const shut = try mk(&t, "build", "shut", .research);
    try t.assign(shut, worker_a);
    try closeTest(&t, shut);

    const theirs = try mk(&t, "build", "theirs", .other);
    try t.assign(theirs, worker_b);

    const seen = try t.inGroup(testing.allocator, "build");
    defer testing.allocator.free(seen);
    try testing.expectEqual(@as(usize, 2), seen.len);

    const worker = try t.forWorker(testing.allocator, "build", worker_a);
    defer testing.allocator.free(worker);
    try testing.expectEqual(@as(usize, 0), worker.len);
}

test "an unassigned task is nobody's, not everybody's" {
    var t = testTasks();
    defer t.deinit();

    _ = try mk(&t, "build", "unclaimed", .feature);

    const seen = try t.forWorker(testing.allocator, "build", nobody);
    defer testing.allocator.free(seen);
    try testing.expectEqual(@as(usize, 0), seen.len);
}

test "tasks belong to a group, so another group's are not shown" {
    var t = testTasks();
    defer t.deinit();

    const here = try mk(&t, "build", "here", .bug);
    try t.assign(here, worker_a);
    const there = try mk(&t, "ops", "there", .research);
    try t.assign(there, worker_a);

    const seen = try t.forWorker(testing.allocator, "build", worker_a);
    defer testing.allocator.free(seen);
    try testing.expectEqual(@as(usize, 1), seen.len);
    try testing.expectEqual(here, seen[0].id);
}

test "a terminal closing leaves the work behind, without an owner" {
    var t = testTasks();
    defer t.deinit();

    const id = try mk(&t, "build", "one", .other);
    try t.assign(id, worker_a);
    t.forgetWithoutRecord(worker_a, 0);

    try testing.expectEqual(nobody, t.get(id).?.owner);
    try testing.expectEqual(State.open, t.get(id).?.state);
}

test "1978: a terminal back as the same session takes its open tasks, and not its finished ones" {
    var t = testTasks();
    defer t.deinit();

    const open = try mk(&t, "build", "one", .other);
    const stuck = try mk(&t, "build", "two", .other);
    const done = try mk(&t, "build", "three", .other);
    const theirs = try mk(&t, "build", "four", .other);
    try t.assign(open, worker_a);
    try t.assign(stuck, worker_a);
    try setProgressTest(&t, stuck, worker_a, .blocked);
    try t.assign(done, worker_a);
    try closeTest(&t, done);
    try t.assign(theirs, worker_b);

    var moved: std.ArrayListUnmanaged(TaskId) = .empty;
    defer moved.deinit(testing.allocator);
    var gone: std.ArrayListUnmanaged(Gone) = .empty;
    defer gone.deinit(testing.allocator);
    try t.reown(testing.allocator, worker_a, 0x9999, "claude-code s-1", 0, &moved, &gone);

    try testing.expectEqualSlices(TaskId, &.{ open, stuck }, moved.items);
    try testing.expectEqual(@as(Id, 0x9999), t.get(open).?.owner);
    try testing.expectEqual(@as(Id, 0x9999), t.get(stuck).?.owner);
    try testing.expectEqual(Progress.blocked, t.get(stuck).?.progress);
    try testing.expectEqual(worker_a, t.get(done).?.owner);
    try testing.expectEqual(worker_b, t.get(theirs).?.owner);
    // And the new terminal is now the one whose word moves it.
    try setProgressTest(&t, open, 0x9999, .working);
}

test "a group going takes its tasks with it" {
    var t = testTasks();
    defer t.deinit();

    _ = try mk(&t, "build", "one", .feature);
    _ = try mk(&t, "ops", "two", .bug);
    t.forgetGroup("build");

    const left = try t.inGroup(testing.allocator, "build");
    defer testing.allocator.free(left);
    try testing.expectEqual(@as(usize, 0), left.len);

    const other = try t.inGroup(testing.allocator, "ops");
    defer testing.allocator.free(other);
    try testing.expectEqual(@as(usize, 1), other.len);
}

test "#1265: renaming a group re-files its tasks and keeps every number" {
    var t = testTasks();
    defer t.deinit();

    const one = try mk(&t, "old", "one", .feature);
    try t.assign(one, worker_a);
    const two = try mk(&t, "old", "two", .bug);
    try closeTest(&t, two);
    const other = try mk(&t, "ops", "elsewhere", .bug);

    try t.renameGroup("old", "new");

    const moved = try t.inGroup(testing.allocator, "new");
    defer testing.allocator.free(moved);
    try testing.expectEqual(@as(usize, 2), moved.len);
    try testing.expectEqual(one, moved[0].id);
    try testing.expectEqual(two, moved[1].id);
    try testing.expectEqual(worker_a, t.get(one).?.owner);
    try testing.expectEqual(State.closed, t.get(two).?.state);

    const left = try t.inGroup(testing.allocator, "old");
    defer testing.allocator.free(left);
    try testing.expectEqual(@as(usize, 0), left.len);

    // Another group's task did not move, and numbering carries on.
    try testing.expectEqualStrings("ops", t.get(other).?.group);
    try testing.expectEqual(other + 1, try mk(&t, "new", "three", .bug));
}

test "a restored task keeps its number and pushes the counter past it" {
    var t = testTasks();
    defer t.deinit();

    try t.restore(.{
        .id = 40,
        .group = "build",
        .title = "from last night",
        .owner = worker_a,
        .state = .open,
        .progress = .working,
    });

    const got = t.get(40).?;
    try testing.expectEqual(worker_a, got.owner);
    try testing.expectEqual(Progress.working, got.progress);

    try testing.expectEqual(@as(TaskId, 41), try mk(&t, "build", "fresh", .research));
}

test "the panel refuses to grow without limit" {
    var t: Tasks = .init(testing.allocator, .{ .max_tasks = 2 });
    defer t.deinit();

    _ = try mk(&t, "build", "one", .other);
    _ = try mk(&t, "build", "two", .feature);
    try testing.expectError(error.TooManyTasks, mk(&t, "build", "three", .bug));
}

test "closing a task does not free its row, so the default must not be a ceiling" {
    // **The two halves of this were each right and together they were a
    // trap.** Closed tasks stay on the panel on purpose -- the person
    // reading it in the morning wants to see what was finished -- and
    // `close` therefore only sets a state, leaving the row where it was.
    // With a ceiling counted against rows, a panel that had done a lot of
    // work stopped being able to record any more, and the error told the
    // caller to close what was finished, which is the one action that
    // cannot help. It happened at 360 rows in one group; the list is one
    // table for every group at once, so the rest came from elsewhere and
    // "this panel is full" was wrong about which panel, too.
    var t: Tasks = .init(testing.allocator, .{});
    defer t.deinit();

    var i: usize = 0;
    while (i < 600) : (i += 1) {
        const id = try mk(&t, "build", "a line", .other);
        try closeTest(&t, id);
    }
    try testing.expectEqual(@as(usize, 600), t.list.items.len);

    // And one more after all of those, which is the case that failed.
    _ = try mk(&t, "build", "the six hundred and first", .other);
}

test "a page hands back a window and says whether there is more" {
    var t = testTasks();
    defer t.deinit();

    var i: usize = 0;
    while (i < 25) : (i += 1) _ = try mk(&t, "build", "a line", .other);

    // Newest first, because that is what a caller almost always wants and a
    // default nobody has to learn is worth more than an extra tool.
    const first = try t.page(testing.allocator, "build", .{ .limit = 10 });
    defer testing.allocator.free(first.tasks);
    try testing.expectEqual(@as(usize, 10), first.tasks.len);
    try testing.expectEqual(@as(TaskId, 25), first.tasks[0].id);
    try testing.expect(first.more);

    const next = try t.page(testing.allocator, "build", .{ .limit = 10, .before = first.tasks[9].id });
    defer testing.allocator.free(next.tasks);
    try testing.expectEqual(@as(TaskId, 15), next.tasks[0].id);
    try testing.expect(next.more);

    const last = try t.page(testing.allocator, "build", .{ .limit = 10, .before = next.tasks[9].id });
    defer testing.allocator.free(last.tasks);
    try testing.expectEqual(@as(usize, 5), last.tasks.len);
    // **`more` is about the walk, not about the page being full.** A page
    // that came back short because the list ran out has to say so, or the
    // caller asks once more for nothing.
    try testing.expect(!last.more);
}

test "a page filtered by state, by owner, and by substring" {
    var t = testTasks();
    defer t.deinit();

    const a = try mk(&t, "build", "the parser is slow", .bug);
    const b = try mk(&t, "build", "the parser is wrong", .bug);
    const c = try mk(&t, "build", "something else", .feature);
    try t.assign(a, worker_a);
    try t.assign(b, worker_b);
    try closeTest(&t, c);

    const open_only = try t.page(testing.allocator, "build", .{ .state = .open });
    defer testing.allocator.free(open_only.tasks);
    try testing.expectEqual(@as(usize, 2), open_only.tasks.len);

    const mine = try t.page(testing.allocator, "build", .{ .owner = worker_a });
    defer testing.allocator.free(mine.tasks);
    try testing.expectEqual(@as(usize, 1), mine.tasks.len);
    try testing.expectEqual(a, mine.tasks[0].id);

    // ASCII case ignored, the same rule `ChatLog.Filter` uses and for the
    // same reason: it is the only thing that can be said about case without
    // knowing the language.
    const matched = try t.page(testing.allocator, "build", .{ .match = "PARSER" });
    defer testing.allocator.free(matched.tasks);
    try testing.expectEqual(@as(usize, 2), matched.tasks.len);

    const both = try t.page(testing.allocator, "build", .{ .match = "parser", .owner = worker_b });
    defer testing.allocator.free(both.tasks);
    try testing.expectEqual(@as(usize, 1), both.tasks.len);
    try testing.expectEqual(b, both.tasks[0].id);
}

test "done-and-unclosed is counted over the group, never through a page" {
    var t = testTasks();
    defer t.deinit();

    const finished = try mk(&t, "build", "finished and waiting", .bug);
    try t.assign(finished, worker_a);
    try setProgressTest(&t, finished, worker_a, .done);

    // A closed one is closed: its worker is done, and so is the task.
    const closed = try mk(&t, "build", "finished and checked off", .bug);
    try t.assign(closed, worker_a);
    try setProgressTest(&t, closed, worker_a, .done);
    try closeTest(&t, closed);

    // A cancelled one is not waiting on anybody either.
    const cancelled = try mk(&t, "build", "called off", .feature);
    try t.assign(cancelled, worker_a);
    try setProgressTest(&t, cancelled, worker_a, .done);
    try cancelTest(&t, cancelled);

    // Still working: not waiting on the supervisor yet.
    _ = try mk(&t, "build", "still going", .other);

    // Another group's finished work is not this group's to report.
    const elsewhere = try mk(&t, "test", "theirs", .bug);
    try t.assign(elsewhere, worker_b);
    try setProgressTest(&t, elsewhere, worker_b, .done);

    try testing.expectEqual(@as(usize, 1), t.countDoneUnclosed("build"));
    try testing.expectEqual(@as(usize, 1), t.countDoneUnclosed("test"));
    try testing.expectEqual(@as(usize, 0), t.countDoneUnclosed("nothing-here"));
}

test "a worker's page is still only its own open work" {
    // **The two views stay two.** A filter reaching across them would let a
    // worker ask for `state = closed` and be answered, and the whole point
    // of the worker view is that the answer to that question is not its
    // business. So paging is a thing done to a view, not a way to pick one.
    var t = testTasks();
    defer t.deinit();

    const mine_open = try mk(&t, "build", "mine, open", .other);
    const mine_closed = try mk(&t, "build", "mine, closed", .other);
    const theirs = try mk(&t, "build", "not mine", .other);
    try t.assign(mine_open, worker_a);
    try t.assign(mine_closed, worker_a);
    try t.assign(theirs, worker_b);
    try closeTest(&t, mine_closed);

    const p = try t.pageForWorker(testing.allocator, "build", worker_a, .{ .state = .closed });
    defer testing.allocator.free(p.tasks);
    try testing.expectEqual(@as(usize, 0), p.tasks.len);

    const q = try t.pageForWorker(testing.allocator, "build", worker_a, .{});
    defer testing.allocator.free(q.tasks);
    try testing.expectEqual(@as(usize, 1), q.tasks.len);
    try testing.expectEqual(mine_open, q.tasks[0].id);
}

test "a task that is not there is not a task" {
    var t = testTasks();
    defer t.deinit();

    try testing.expectError(error.NoSuchTask, closeTest(&t, 7));
    try testing.expectError(error.NoSuchTask, cancelTest(&t, 7));
    try testing.expectError(error.NoSuchTask, t.assign(7, worker_a));
    try testing.expectError(error.NoSuchTask, setProgressTest(&t, 7, worker_a, .done));
    try testing.expect(t.get(7) == null);
}

test "the panel stores what the chapter says it stores and no more" {
    // The red line, made mechanical. A field added here without going back
    // to `dev-docs/poltergeist/tasks.md` fails this, which is the only form of
    // "do not let it grow into a task system" that outlives whoever wrote
    // the sentence.
    const names = comptime blk: {
        var out: []const []const u8 = &.{};
        for (@typeInfo(Task).@"struct".fields) |f| out = out ++ [_][]const u8{f.name};
        break :blk out;
    };

    // ⚠️ **`kind` was added on 2026-09-09, and the chapter was changed
    // first** -- which is the whole procedure this test exists to force. It
    // is written here as well as there because this list is what somebody
    // edits when they want a seventh field, and the sentence they need to
    // read is "go and change the chapter", not "add a string".
    //
    // What the chapter now says, in one line: the panel stores **who is
    // doing which piece of work, how far along it is, and what kind of work
    // it is** -- because a supervisor sorting a night's panel was doing it
    // by reading titles, and a convention written into titles is not
    // something anything can filter on.
    const allowed = [_][]const u8{ "id", "group", "title", "body", "acceptance", "creator", "related", "dispatched", "owner_session", "conclusion", "cancel_reason", "owner", "state", "progress", "kind", "members", "squad", "worktree", "spans" };
    try testing.expectEqual(allowed.len, names.len);
    for (names) |n| {
        var ok = false;
        for (allowed) |a| {
            if (std.mem.eql(u8, a, n)) ok = true;
        }
        if (!ok) {
            std.debug.print("\nTask gained a field: {s}\n", .{n});
            return error.TestUnexpectedResult;
        }
    }
}

// -- squad (task 2439) ------------------------------------------------------

const worker_c: Id = 0x4444;

test "squad: 一张任务可以挂三个成员，owner 是牵头人" {
    var t = testTasks();
    defer t.deinit();

    const id = try mk(&t, "build", "ship it", .other);
    try t.join(id, "开发", "dev", worker_a, "claude-code aaaa1111", 100, true);
    try t.join(id, "测试", "test", worker_b, "claude-code bbbb2222", 110, false);
    try t.join(id, "审核", "review", worker_c, "claude-code cccc3333", 120, false);

    const task = t.get(id).?;
    try testing.expectEqual(@as(usize, 3), task.members.len);
    try testing.expectEqual(worker_a, task.owner);
    try testing.expectEqualStrings("测试", task.members[1].alias);
    try testing.expectEqual(worker_b, task.members[1].id);
    try testing.expectEqual(Slot.filled, task.members[2].slot);

    try testing.expectError(error.DuplicateAlias, t.addSlot(id, "测试", "test"));
    try testing.expectError(error.MemberTaken, t.join(id, "开发", "dev", worker_b, "", 130, false));
}

test "squad: 位的三态 empty/filled/vacated 互相分得开" {
    var t = testTasks();
    defer t.deinit();

    const id = try mk(&t, "build", "ship it", .other);
    try t.addSlot(id, "测试", "test");
    try testing.expectEqual(Slot.empty, t.get(id).?.members[0].slot);

    try t.join(id, "测试", "test", worker_b, "claude-code bbbb2222", 100, false);
    try testing.expectEqual(Slot.filled, t.get(id).?.members[0].slot);

    try t.leave(id, "测试", 200);
    const m = t.get(id).?.members[0];
    try testing.expect(m.slot == .vacated);
    // Both of the others have no terminal too; the slot is all that
    // separates "never opened" from "closed".
    try testing.expectEqual(nobody, m.id);
}

test "squad: 小队任务的 progress 只由牵头人写；非牵头人成员 → NotLead，非成员 → NotYours；单人任务的 owner 照旧能写" {
    var t = testTasks();
    defer t.deinit();

    const id = try mk(&t, "build", "ship it", .other);
    try t.join(id, "开发", "dev", worker_a, "", 100, true);
    try t.join(id, "测试", "test", worker_b, "", 110, false);

    try setProgressTest(&t, id, worker_a, .working);
    try testing.expectEqual(Progress.working, t.get(id).?.progress);
    try testing.expectError(error.NotLead, setProgressTest(&t, id, worker_b, .done));
    try testing.expectError(error.NotYours, setProgressTest(&t, id, worker_c, .done));
    try testing.expectEqual(Progress.working, t.get(id).?.progress);

    // A task with no squad is unchanged: its owner writes, others do not.
    const solo = try mk(&t, "build", "alone", .other);
    try t.assign(solo, worker_a);
    try setProgressTest(&t, solo, worker_a, .done);
    try testing.expectError(error.NotYours, setProgressTest(&t, solo, worker_b, .done));
}

test "squad: 终端关掉后位 vacated，任务不关，牵头人退回 nobody" {
    var t = testTasks();
    defer t.deinit();

    const id = try mk(&t, "build", "ship it", .other);
    try t.join(id, "开发", "dev", worker_a, "claude-code aaaa1111", 100, true);
    try t.join(id, "测试", "test", worker_b, "claude-code bbbb2222", 110, false);

    t.forgetWithoutRecord(worker_a, 500);

    const task = t.get(id).?;
    try testing.expectEqual(State.open, task.state);
    try testing.expectEqual(nobody, task.owner);
    try testing.expectEqual(Slot.vacated, task.members[0].slot);
    try testing.expectEqual(Slot.filled, task.members[1].slot);
    try testing.expectEqual(@as(?i64, 500), task.spans[0].to_ms);
    try testing.expectEqual(@as(?i64, null), task.spans[1].to_ms);

    // Nobody leads, so nobody can report -- on purpose.
    try testing.expectError(error.NotLead, setProgressTest(&t, id, worker_b, .done));
}

test "squad: forget 把传入的时间写进 span 的 to_ms，不是零" {
    var t = testTasks();
    defer t.deinit();
    const id = try mk(&t, "build", "ship it", .other);
    try t.join(id, "开发", "dev", worker_a, "", 100, true);
    t.forgetWithoutRecord(worker_a, 4242);
    const task = t.get(id).?;
    try testing.expectEqual(@as(i64, 100), task.spans[0].from_ms);
    try testing.expectEqual(@as(?i64, 4242), task.spans[0].to_ms);
}

test "squad: 无成员的旧任务读出来等价于一个无别名成员，且不写回记录" {
    var t = testTasks();
    defer t.deinit();

    const id = try mk(&t, "build", "old", .other);
    try t.assign(id, worker_a);

    const ms = try membersOf(testing.allocator, t.get(id).?);
    defer testing.allocator.free(ms);
    try testing.expectEqual(@as(usize, 1), ms.len);
    try testing.expectEqualStrings("", ms[0].alias);
    try testing.expectEqual(worker_a, ms[0].id);
    try testing.expectEqual(Slot.filled, ms[0].slot);

    // Read, not written back.
    try testing.expectEqual(@as(usize, 0), t.get(id).?.members.len);
    try testing.expectEqual(@as(usize, 0), t.get(id).?.spans.len);

    const none = try mk(&t, "build", "nobody", .other);
    const ms2 = try membersOf(testing.allocator, t.get(none).?);
    defer testing.allocator.free(ms2);
    try testing.expectEqual(Slot.empty, ms2[0].slot);
}

test "squad: spans 给出 (alias, id, session, from_ms, to_ms)，open 区间 to_ms 为空" {
    var t = testTasks();
    defer t.deinit();

    const id = try mk(&t, "build", "ship it", .other);
    try t.join(id, "测试", "test", worker_b, "claude-code bbbb2222", 100, false);
    try t.leave(id, "测试", 300);
    try t.join(id, "测试", "test", worker_c, "claude-code cccc3333", 400, false);

    const sp = try spans(testing.allocator, t.get(id).?);
    defer testing.allocator.free(sp);
    try testing.expectEqual(@as(usize, 2), sp.len);
    try testing.expectEqualStrings("测试", sp[0].alias);
    try testing.expectEqual(worker_b, sp[0].id);
    try testing.expectEqualStrings("claude-code bbbb2222", sp[0].session);
    try testing.expectEqual(@as(i64, 100), sp[0].from_ms);
    try testing.expectEqual(@as(?i64, 300), sp[0].to_ms);
    try testing.expectEqual(worker_c, sp[1].id);
    try testing.expectEqual(@as(?i64, null), sp[1].to_ms);
}

test "squad: 2470 noteSession 回填 join 时为空的 session，成员和 span 都有值" {
    var t = testTasks();
    defer t.deinit();
    const id = try mk(&t, "build", "ship it", .other);
    try t.join(id, "开发", "dev", worker_b, "", 100, false);
    try testing.expectEqualStrings("", t.get(id).?.members[0].session);

    var changed: std.ArrayListUnmanaged(TaskId) = .empty;
    defer changed.deinit(testing.allocator);
    try t.noteSession(testing.allocator, worker_b, "claude-code aaaa1111", 200, &changed);
    try testing.expectEqual(@as(usize, 1), changed.items.len);
    const task = t.get(id).?;
    try testing.expectEqualStrings("claude-code aaaa1111", task.members[0].session);
    try testing.expectEqual(@as(usize, 1), task.spans.len);
    try testing.expectEqualStrings("claude-code aaaa1111", task.spans[0].session);
    try testing.expectEqual(@as(i64, 100), task.spans[0].from_ms);
    try testing.expectEqual(@as(?i64, null), task.spans[0].to_ms);

    // The same session again is no news.
    changed.clearRetainingCapacity();
    try t.noteSession(testing.allocator, worker_b, "claude-code aaaa1111", 300, &changed);
    try testing.expectEqual(@as(usize, 0), changed.items.len);
    try testing.expectEqual(@as(usize, 1), t.get(id).?.spans.len);
}

test "squad: 2470 同一终端换 session：旧 span 在 at_ms 关掉，另开一段新的" {
    var t = testTasks();
    defer t.deinit();
    const id = try mk(&t, "build", "ship it", .other);
    try t.join(id, "开发", "dev", worker_b, "claude-code aaaa1111", 100, false);

    var changed: std.ArrayListUnmanaged(TaskId) = .empty;
    defer changed.deinit(testing.allocator);
    try t.noteSession(testing.allocator, worker_b, "claude-code bbbb2222", 500, &changed);
    const task = t.get(id).?;
    try testing.expectEqualStrings("claude-code bbbb2222", task.members[0].session);
    try testing.expectEqual(@as(usize, 2), task.spans.len);
    try testing.expectEqualStrings("claude-code aaaa1111", task.spans[0].session);
    try testing.expectEqual(@as(?i64, 500), task.spans[0].to_ms);
    try testing.expectEqualStrings("claude-code bbbb2222", task.spans[1].session);
    try testing.expectEqual(@as(i64, 500), task.spans[1].from_ms);
    try testing.expectEqual(@as(?i64, null), task.spans[1].to_ms);
}

test "squad: 2470 不是成员的终端调 noteSession，什么都不改" {
    var t = testTasks();
    defer t.deinit();
    const id = try mk(&t, "build", "ship it", .other);
    try t.join(id, "开发", "dev", worker_b, "", 100, false);

    var changed: std.ArrayListUnmanaged(TaskId) = .empty;
    defer changed.deinit(testing.allocator);
    try t.noteSession(testing.allocator, worker_c, "claude-code cccc3333", 200, &changed);
    try testing.expectEqual(@as(usize, 0), changed.items.len);
    const task = t.get(id).?;
    try testing.expectEqualStrings("", task.members[0].session);
    try testing.expectEqualStrings("", task.spans[0].session);
    try testing.expectEqual(@as(usize, 1), task.spans.len);
}

test "squad: 2470 join 时终端已知 session（先 join 空串再立刻回填），成员和 span 都有值" {
    var t = testTasks();
    defer t.deinit();
    const id = try mk(&t, "build", "ship it", .other);
    // What `App.taskJoin` does for an agent that is already running.
    try t.join(id, "开发", "dev", worker_b, "", 100, false);
    var changed: std.ArrayListUnmanaged(TaskId) = .empty;
    defer changed.deinit(testing.allocator);
    try t.noteSession(testing.allocator, worker_b, "claude-code aaaa1111", 100, &changed);
    const task = t.get(id).?;
    try testing.expectEqualStrings("claude-code aaaa1111", task.members[0].session);
    try testing.expectEqual(@as(usize, 1), task.spans.len);
    try testing.expectEqualStrings("claude-code aaaa1111", task.spans[0].session);
}

// -- task records v2 (task 3499) -------------------------------------------

/// `n` copies of a three-byte Chinese character: `n` Unicode scalar
/// values, `3n` bytes. **Scalar values, not bytes** is the whole point of
/// the floor, and a test that counted bytes would pass a body of twenty
/// characters.
fn cjkBody(buf: []u8, n: usize) []const u8 {
    var i: usize = 0;
    while (i < n) : (i += 1) @memcpy(buf[i * 3 ..][0..3], "任");
    return buf[0 .. n * 3];
}

test "3499: the body floor counts Unicode scalar values, and the body is not the title" {
    var t = testTasks();
    defer t.deinit();

    var buf60: [180]u8 = undefined;
    var buf59: [177]u8 = undefined;
    // 60 Chinese characters = 180 bytes = 60 scalar values: through.
    const id = try t.create("build", "任务", cjkBody(&buf60, 60), "验收", .feature, worker_a, &.{});
    try testing.expectEqualStrings(cjkBody(&buf60, 60), t.get(id).?.body);
    // 59: refused, though it is 177 bytes.
    try testing.expectError(
        error.BodyTooShort,
        t.create("build", "任务二", cjkBody(&buf59, 59), "验收", .feature, worker_a, &.{}),
    );

    var ascii59: [59]u8 = @splat('a');
    try testing.expectError(error.BodyTooShort, t.create("build", "x", &ascii59, "验收", .feature, worker_a, &.{}));

    try testing.expectError(
        error.BodyEqualsTitle,
        t.create("build", "identical", "identical", "验收", .feature, worker_a, &.{}),
    );
    try testing.expectError(
        error.EmptyAcceptance,
        t.create("build", "x", cjkBody(&buf60, 60), "  \n ", .feature, worker_a, &.{}),
    );
    // Invalid UTF-8 is not a lossy string: it is refused.
    const bad = [_]u8{ 0xff, 0xfe, 0xfd };
    try testing.expectError(
        error.BadBody,
        t.create("build", "x", &bad, "验收", .feature, worker_a, &.{}),
    );
}

test "3499: related is same-group, existing, not itself, no repeats, and bounded" {
    var t = testTasks();
    defer t.deinit();
    var buf: [180]u8 = undefined;
    const body = cjkBody(&buf, 60);

    const a = try t.create("build", "a", body, "验收", .feature, worker_a, &.{});
    const b = try t.create("build", "b", body, "验收", .bug, worker_a, &.{});
    const other = try t.create("ops", "elsewhere", body, "验收", .research, worker_a, &.{});

    const c = try t.create("build", "c", body, "验收", .other, worker_a, &.{ a, b });
    try testing.expectEqualSlices(TaskId, &.{ a, b }, t.get(c).?.related);

    try testing.expectError(error.BadRelated, t.create("build", "d", body, "验收", .other, worker_a, &.{999}));
    try testing.expectError(error.BadRelated, t.create("build", "d", body, "验收", .other, worker_a, &.{other}));
    try testing.expectError(error.BadRelated, t.create("build", "d", body, "验收", .other, worker_a, &.{ a, a }));
    // A task cannot refer to itself: the number is not known until it is
    // made, so the only way to say it is a reference that does not exist
    // yet -- and that is `BadRelated` for the other reason.
    try testing.expectError(error.BadRelated, t.setRelated(c, &.{c}));
}

test "3499: working on a task with a body needs a dispatch to this holder and session" {
    var t = testTasks();
    defer t.deinit();
    var buf: [180]u8 = undefined;

    const id = try t.create("build", "ship it", cjkBody(&buf, 60), "验收", .feature, 0x1111, &.{});
    try t.assign(id, worker_a);

    // Nobody was sent it: refused.
    try testing.expectError(error.NotDispatched, t.setProgress(id, worker_a, .working, "", "claude-code s1"));
    try testing.expectEqual(Progress.queued, t.get(id).?.progress);

    // A dispatch to this terminal and session: allowed.
    try t.markDispatched(id, "", worker_a, "claude-code s1", 10);
    try t.setProgress(id, worker_a, .working, "", "claude-code s1");
    try testing.expectEqual(Progress.working, t.get(id).?.progress);

    // The same terminal, a new session (/clear): the old send is not
    // inherited.
    try testing.expectError(error.NotDispatched, t.setProgress(id, worker_a, .working, "", "claude-code s2"));
    // A different agent in the same seat: neither. (The seat of a task
    // with no squad is its owner, so moving the task is what replacing the
    // holder means. A different terminal with the *same* session is the
    // same resumed agent, and that case is allowed on purpose.)
    try t.assign(id, worker_b);
    try testing.expectError(error.NotDispatched, t.setProgress(id, worker_b, .working, "", "claude-code s9"));
}

test "3499: a replacement terminal in a squad seat does not inherit the send" {
    var t = testTasks();
    defer t.deinit();
    var buf: [180]u8 = undefined;

    const id = try t.create("build", "ship it", cjkBody(&buf, 60), "验收", .feature, 0x1111, &.{});
    try t.addSlot(id, "开发", "dev");
    try t.join(id, "开发", "dev", worker_a, "claude-code s1", 10, true);
    try t.markDispatched(id, "开发", worker_a, "claude-code s1", 20);
    try t.setProgress(id, worker_a, .working, "", "claude-code s1");

    // The seat is given up and taken by another terminal.
    try t.leave(id, "开发", 30);
    try t.join(id, "开发", "dev", worker_b, "claude-code s2", 40, true);
    try testing.expectError(error.NotDispatched, t.setProgress(id, worker_b, .working, "", "claude-code s2"));
}

test "3499: an old task still moves, closes and cancels, but needs today's words" {
    var t = testTasks();
    defer t.deinit();

    // A task from before the body existed: `""` is what that means, and
    // nothing may ask for it through `create`.
    try t.restore(.{ .id = 3499, .group = "build", .title = "from before", .owner = worker_a, .state = .open, .progress = .queued });
    // The dispatch guard does not apply: there is no body to have sent.
    try t.setProgress(3499, worker_a, .working, "", "");
    try testing.expectEqual(Progress.working, t.get(3499).?.progress);

    // A close still needs a conclusion, even for it.
    try testing.expectError(error.EmptyConclusion, t.close(3499, "  "));
    try t.close(3499, "checked it by hand");
    try testing.expectEqual(State.closed, t.get(3499).?.state);

    try t.restore(.{ .id = 3500, .group = "build", .title = "called off", .state = .open, .progress = .queued });
    try testing.expectError(error.EmptyReason, t.cancel(3500, ""));
    try t.cancel(3500, "no longer wanted");
    try testing.expectEqual(State.cancelled, t.get(3500).?.state);
}

test "3499: blocked needs a reason and every other progress does not" {
    var t = testTasks();
    defer t.deinit();
    var buf: [180]u8 = undefined;
    const id = try t.create("build", "ship it", cjkBody(&buf, 60), "验收", .feature, 0x1111, &.{});
    try t.assign(id, worker_a);
    try t.markDispatched(id, "", worker_a, "", 1);

    try testing.expectError(error.EmptyReason, t.setProgress(id, worker_a, .blocked, "  ", ""));
    try t.setProgress(id, worker_a, .blocked, "waiting on a review", "");
    try testing.expectEqual(Progress.blocked, t.get(id).?.progress);
    try t.setProgress(id, worker_a, .queued, "", "");
}

test "worktree: 任务的树状态由 kind 给默认；已建的树不会被改回 planned" {
    try testing.expectEqual(WorktreeState.planned, WorktreeState.forKind(.feature));
    try testing.expectEqual(WorktreeState.planned, WorktreeState.forKind(.bug));
    try testing.expectEqual(WorktreeState.none, WorktreeState.forKind(.research));
    try testing.expectEqual(WorktreeState.none, WorktreeState.forKind(.other));

    var tasks: Tasks = .init(testing.allocator, .{});
    defer tasks.deinit();
    const id = try mk(&tasks, "build", "t", .bug);
    // Not said yet: the state a task has before anyone is asked.
    try testing.expectEqual(WorktreeState.unset, tasks.get(id).?.worktree);
    try tasks.setWorktree(id, .planned);
    try tasks.setWorktree(id, .made);
    try tasks.setWorktree(id, .planned);
    try testing.expectEqual(WorktreeState.made, tasks.get(id).?.worktree);
    try testing.expectError(error.NoSuchTask, tasks.setWorktree(99, .none));
}

test "3928: Web Debugger dispatch generation is stable until the seat or dispatch changes" {
    var t = testTasks();
    defer t.deinit();
    var buf: [180]u8 = undefined;
    const id = try t.create("build", "ship", cjkBody(&buf, 60), "验收", .feature, worker_a, &.{});
    try t.addSlot(id, "开发", "dev");
    try t.join(id, "开发", "dev", worker_a, "codex s1", 10, true);
    try t.markDispatched(id, "开发", worker_a, "", 20);
    try testing.expect(webDispatchGeneration(t.get(id).?, "开发", worker_a, "codex s1", "s1-full") == null);

    try t.markDispatchedForSession(id, "开发", worker_a, "codex s1", "s1-full", 20);
    const generation = webDispatchGeneration(t.get(id).?, "开发", worker_a, "codex s1", "s1-full").?;
    try testing.expectEqual(@as(?u64, generation), webDispatchGeneration(t.get(id).?, "开发", worker_a, "codex s1", "s1-full"));
    try testing.expect(webDispatchGeneration(t.get(id).?, "开发", worker_a, "codex s1", "s1-replacement") == null);

    try t.markDispatchedForSession(id, "开发", worker_a, "codex s1", "s1-full", 20);
    try testing.expect(webDispatchGeneration(t.get(id).?, "开发", worker_a, "codex s1", "s1-full").? != generation);

    try t.leave(id, "开发", 30);
    try t.join(id, "开发", "dev", worker_b, "codex s1", 40, true);
    try testing.expect(webDispatchGeneration(t.get(id).?, "开发", worker_b, "codex s1", "s1-full") == null);
}

test "3928: pending managed seat is invisible to spans and same-value owner changes win" {
    const t = std.testing;
    var tasks: Tasks = .init(t.allocator, .{});
    defer tasks.deinit();
    const task = try tasks.createLegacy("work", "managed publication", .feature);
    try tasks.join(task, "lead", "worker", 7, "old-session", 10, true);
    try tasks.addSlot(task, "other", "worker");

    const pending = try tasks.reserveManagedSeat(task, "lead", 8, true);
    try tasks.join(task, "other", "worker", 9, "other-session", 11, false);
    const current = tasks.get(task).?;
    try t.expectEqual(@as(Id, 7), current.members[0].id);
    try t.expectEqual(@as(Id, 7), current.owner);
    try t.expectEqual(@as(usize, 2), current.spans.len);
    try t.expect(current.spans[0].to_ms == null);
    try t.expect(current.spans[1].id == 9);
    try t.expectError(error.MemberTaken, tasks.prepareManagedSeatCommit(pending, 12));

    const taken_over = try tasks.reserveManagedSeat(task, "lead", 8, true);
    try tasks.assign(task, 7);
    try t.expectError(error.MemberTaken, tasks.prepareManagedSeatCommit(taken_over, 13));
    try t.expectEqual(@as(Id, 7), tasks.get(task).?.owner);

    const dispatched = try tasks.reserveManagedSeat(task, "lead", 8, true);
    try tasks.markDispatched(task, "lead", 7, "old-session", 14);
    try t.expectError(error.MemberTaken, tasks.prepareManagedSeatCommit(dispatched, 15));
    try t.expect(tasks.get(task).?.dispatched[0].live);

    const accepted = try tasks.reserveManagedSeat(task, "lead", 8, true);
    const ready = try tasks.prepareManagedSeatCommit(accepted, 16);
    tasks.applyManagedSeatCommit(accepted, ready);
    const applied = tasks.get(task).?;
    try t.expectEqual(@as(Id, 8), applied.owner);
    try t.expectEqual(@as(?i64, 16), applied.spans[0].to_ms);
    try t.expectEqual(@as(Id, 8), applied.spans[2].id);
}
