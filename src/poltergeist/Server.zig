//! The local socket Poltergeist listens on, and the tokens that identify
//! who is calling.
//!
//! Each surface gets its own token when its pty environment is built. The
//! server keeps the token-to-terminal mapping, so a caller proves which
//! terminal it is by holding that terminal's token and never by claiming an
//! id. An agent that talks its way into another agent's socket session
//! still cannot claim to be it.
//!
//! Unix socket only, never a network port: otherwise any process on the
//! machine could type into every terminal the user has open.
//!
//! Threading. The listener and each connection run on their own threads,
//! but no request is *executed* there -- the bus and the surfaces belong to
//! the app thread. A connection thread hands the app a `Pending`, waits on
//! its semaphore, and writes whatever came back. That wait is bounded: a
//! request that the app never gets to must not wedge a connection forever.
//!
//! See `dev-docs/poltergeist/mcp.md`.

const Server = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const net = std.Io.net;
const posix = std.posix;

const Bus = @import("Bus.zig");
const transport = @import("transport.zig");
const rpc = @import("rpc.zig");
const wire = @import("wire.zig");
const agent_cli = @import("agent_cli.zig");
const Plugin = @import("Plugin.zig");
const Pairing = @import("WebDebuggerPairing.zig");
const WebDom = @import("WebDom.zig");
const WebAttach = @import("WebAttach.zig");

const log = std.log.scoped(.poltergeist);

/// Longest request we will read. A request carries an id, a short string
/// and a couple of numbers; anything larger is a mistake or an attack.
/// The line and its newline both count. `pub` for `+hook`, whose approvals
/// carry a whole tool call and so are the one request that can reach it.
pub const max_request_bytes = 64 * 1024;

/// The cap when nobody says otherwise, and the bounds a setting is held to.
///
/// **This used to be `const max_connections = 16` with a comment calling it
/// generous.** It was generous for the shape the author had in mind -- one
/// person, a handful of terminals -- and it was measured full on an ordinary
/// working day: fifteen agent CLIs alive at once, every one with a running
/// parent, so nothing had leaked and nothing could be reclaimed. Past that
/// point every new terminal is refused for as long as the others live, and
/// the refusal does not heal on its own.
///
/// ⚠️ **A slot is a connection, and one agent terminal holds two** (task
/// 3281): its tool calls, and a notifier parked in `persona_wait`
/// (`cli/mcp.zig::notifier`). Each registered upstream adds one more. So the
/// number of terminals this admits is `limit / (2 + M)`, not `limit` -- and
/// `64`, which was right for one connection per terminal on 2026-09-10, was
/// quietly half of that a week later when the notifier landed, and stayed
/// wrong for seven weeks. See `Config.@"poltergeist-max-agents"` for the
/// counting, the measurement and what a full table still costs.
///
/// **The default is the ceiling** (`limit_max_connections`), and that is
/// deliberate: `slotCount` clamps anything larger, so a default below the
/// ceiling would mean the code can do more than the configuration it ships
/// with ever asks for.
///
/// These bounds are here because a connection is a thread whose stack frame
/// holds a 64 KiB read and a 16 KiB write buffer, and because the array is
/// allocated once at startup: zero would refuse everything and a very large
/// value would reserve memory for connections that will never arrive.
///
/// **512 (task 3282) is where the ceiling is now, and it was raised with a
/// measurement rather than an adjective.** A full table is 512 connection
/// threads (`std.Thread` reserves 16 MiB of address space each, and the two
/// buffers touch 80 KiB of it), 512 socket descriptors, and a slot array of
/// 1,110,016 bytes (`@sizeOf(Slot) = 2168`, measured on this tree). The
/// readings and the limits they were taken against are in
/// `Config.@"poltergeist-max-agents"`. The shutdown path's
/// `[limit_max_connections]?std.Thread` on the stack grows from 4 KiB to
/// 8 KiB, which is why that array is still allowed to be a local.
pub const default_max_connections: usize = limit_max_connections;

/// Room for a slot's sighting: every adapter's names and their values,
/// checked to be short (`Plugin.AgentCli`, `agent_cli.Sighting`).
const max_sighting = 2048;
/// Most variables a sighting carries, across all adapters.
const max_sighting_env = 16;
pub const min_max_connections = 1;
pub const limit_max_connections = 512;

/// How many connections `init` makes room for when asked for
/// `max_connections` (`poltergeist-max-agents`): clamped rather than
/// rejected. **The most agents' requests that can be in flight at once**,
/// since each connection is lock-step -- which is what the app's queue for
/// them is sized by (task 1730, `App.poltergeist_requests`).
pub fn slotCount(max_connections: usize) usize {
    return std.math.clamp(max_connections, min_max_connections, limit_max_connections);
}

/// One connection's thread and socket, kept so shutdown can close the
/// socket -- which is what unblocks a thread parked in read -- and then
/// join the thread.
const Slot = struct {
    /// Owned from claim until the reaper joins the old thread. A retired
    /// connection clears stream before it can set finished.
    occupied: bool = false,
    thread: ?std.Thread = null,
    stream: ?transport.Conn = null,

    /// Who this connection proved itself to be, once its handshake is
    /// through. `null` until then, and `null` again the moment the
    /// connection is over.
    ///
    /// **This is what makes "is an agent listening in that terminal" a
    /// question anything can ask.** The handshake already resolves a token
    /// to a `Caller` (see `connectionMain`), but it used to resolve it into
    /// a local and nothing outside that thread could see it. Notices are
    /// typed into a terminal as if a person had typed them, and typed into
    /// one running a bare shell they are *executed* -- so the party doing
    /// the typing has to be able to ask this.
    ///
    /// **Cleared where `stream` is cleared, not in `releaseSlot`.** The slot
    /// is only wiped when the accept loop reaps the finished thread, which
    /// is later -- and in between, this would still name a terminal whose
    /// agent has already gone.
    caller: ?Bus.Caller = null,

    /// The connection said, when it authenticated, that it only waits to be
    /// told things (`Kind.listens`). Cleared with `caller`.
    listens: bool = false,

    /// Which time an agent has been connected from its terminal, for an
    /// agent's connection (`agentRound`); 0 for one that listens. Cleared
    /// with `caller`.
    round: u64 = 0,

    /// A different lifetime from the terminal's shared agent round.
    connection_id: ?ConnectionId = null,
    flow_observation: ?FlowObservation = null,
    /// Kept until the slot closes, even after rotation. A previously bound
    /// stream cannot be reused as a newly verified session's stream.
    session_epoch: ?SessionEpoch = null,
    /// Only a Web Debugger read can be canceled on session invalidation.
    web_read: ?*Pending = null,
    web_sending: bool = false,

    /// What the connection said about the program that started it
    /// (`agent_cli.Sighting`), checked and written back compactly as
    /// `{"pid":…,"env":{…}}`; empty when it said nothing. **In the slot
    /// itself, not allocated**, because a slot is wiped by assigning `.{}`
    /// in four places and an allocation would leak at each. Cleared with
    /// `caller`.
    sighting: [max_sighting]u8 = undefined,
    sighting_len: u16 = 0,

    /// Set by the connection thread on its way out, so the accept loop can
    /// reap it without blocking.
    finished: std.atomic.Value(bool) = .init(false),
};

pub const ListenerId = enum(u64) { _ };
pub const ConnectionId = enum(u64) { _ };
pub const SessionEpoch = enum(u64) { _ };

/// Installed by the App to gate binding, read submission and reply send.
pub const VerifiedSessionGate = struct {
    ctx: *anyopaque,
    live: *const fn (*anyopaque, ListenerId, Bus.Id, SessionEpoch) bool,

    fn allows(self: VerifiedSessionGate, listener_id: ListenerId, terminal_id: Bus.Id, epoch: SessionEpoch) bool {
        return self.live(self.ctx, listener_id, terminal_id, epoch);
    }
};

const WebReadGate = struct {
    gate: VerifiedSessionGate,
    listener_id: ListenerId,
    terminal_id: Bus.Id,
    epoch: SessionEpoch,
};

const VerifiedSession = struct {
    epoch: SessionEpoch,
    active: bool = true,
};

/// Observation from the actual authenticated connection, not evidence of its
/// CLI session. Only the trusted launch verifier can establish the relation.
pub const AuthenticatedFlow = struct {
    listener_id: ListenerId,
    id: ConnectionId,
    terminal_id: Bus.Id,
    peer: ?transport.Peer,
    observed_ms: u64 = 0,

    pub fn identity(self: AuthenticatedFlow) ManagedMcpFlow {
        return .{ .listener_id = self.listener_id, .id = self.id, .terminal_id = self.terminal_id };
    }
};

/// Identifies a physical accepted connection, without asserting which CLI
/// session owns it. Only the trusted launcher may supply the separate proof.
pub const ManagedMcpFlow = struct {
    listener_id: ListenerId,
    id: ConnectionId,
    terminal_id: Bus.Id,

    pub fn eql(self: ManagedMcpFlow, other: ManagedMcpFlow) bool {
        return self.listener_id == other.listener_id and self.id == other.id and self.terminal_id == other.terminal_id;
    }
};

pub const AuthenticatedFlowEnd = struct {
    pub const Reason = enum { connection_closed, session_invalidated, listener_retired };

    listener_id: ListenerId,
    id: ConnectionId,
    terminal_id: Bus.Id,
    reason: Reason,
};

const FlowObservation = struct {
    listener_id: ListenerId,
    registered: bool = false,
    ended_while_registering: ?AuthenticatedFlowEnd.Reason = null,

    /// Caller holds slots_mutex. The first retirement wins. An in-flight
    /// observation publishes its end only if registration succeeds.
    fn end(slot: *Slot, reason: AuthenticatedFlowEnd.Reason) ?AuthenticatedFlowEnd {
        const observation = if (slot.flow_observation) |*value| value else return null;
        if (!observation.registered) {
            if (observation.ended_while_registering == null) observation.ended_while_registering = reason;
            return null;
        }
        const ended: AuthenticatedFlowEnd = .{
            .listener_id = observation.listener_id,
            .id = slot.connection_id.?,
            .terminal_id = slot.caller.?.terminalId().?,
            .reason = reason,
        };
        slot.flow_observation = null;
        return ended;
    }
};

const AuthenticatedFlowEnds = struct {
    events: [limit_max_connections]AuthenticatedFlowEnd = undefined,
    len: usize = 0,

    fn add(self: *AuthenticatedFlowEnds, ended: ?AuthenticatedFlowEnd) void {
        const event = ended orelse return;
        self.events[self.len] = event;
        self.len += 1;
    }

    fn deliver(self: *const AuthenticatedFlowEnds, submit: Submit) void {
        for (self.events[0..self.len]) |event| submit.callAuthenticatedFlowEnd(event);
    }
};

// Old tickets and callbacks can survive a listener restart. IDs are never
// recycled during the lifetime of the Polter process, including at overflow.
var next_web_identity: std.atomic.Value(u64) = .init(1);

fn nextWebIdentity(comptime T: type) ?T {
    var next = next_web_identity.load(.monotonic);
    while (next != 0) {
        if (next_web_identity.cmpxchgWeak(next, next +% 1, .monotonic, .monotonic)) |actual| {
            next = actual;
        } else return @enumFromInt(next);
    }
    return null;
}

/// What a connection says it is, beside its token in `auth`.
///
/// **Accounting, never authority** (the rule `cli/mcp_slot.zig` set down
/// for this field before anything sent it): the token decides who a
/// connection is and what it may reach, and nothing here grants or takes
/// away a request it may make. What it changes is one answer --
/// `agentPresent` -- and why is #1498.
///
/// # The defect
///
/// `+mcp` holds two connections: the one an agent's tool calls go over,
/// and a notifier that parks a `persona_wait` here for up to
/// `PersonaWaits.timeout_ms` (30 s). A thread serving a parked request is
/// waiting on its answer, not reading its socket, so it learns its client
/// has gone only when the wait comes back. Until then that slot still named
/// the terminal, and `agentPresent` said an agent was there for up to half
/// a minute after the CLI had exited. Measured on a Mac (round seven): a
/// worker's pane stopped with ctrl+c was not used again 3 s later and was
/// at 34 s. Worse, and the reason this is not a matter of speed: a notice
/// in that half minute is *typed* into what is by then a bare shell
/// (`App.noticeFor`), which runs it.
///
/// So a connection that only listens says so, and is not counted. Whether
/// an agent is there is answered by the connection its tool calls use,
/// which `+mcp` opens first and holds until it exits.
///
/// **No `kind`, or one this build does not know, is an agent.** An older
/// `+mcp` connects to a newer Polter saying nothing -- the host's MCP config
/// records a path, and the binary behind it can be replaced -- and today
/// that is what every connection is. Reading silence as "listens" would
/// make every agent of an older build look absent, and notices to it would
/// be printed where it never reads them.
pub const Kind = enum {
    /// Carries an agent's tool calls. Sends no `kind`, as every client did
    /// before there was one.
    agent,
    /// `+mcp`'s second connection, which parks `persona_wait`.
    notifier,
    /// A `+mcp-slot` process, which asks about its slot and waits.
    slot,
    /// `+hook`, `+launch` and `+statusline` saying one thing and going
    /// (task 1747). Not an agent: `+launch` says `hooks_expected` this way
    /// before its CLI has started, and counted, that one request made the
    /// launch it announced "connected" from its first millisecond -- the
    /// minute with no agent (`Bus.launchWithNoAgent`) then never ran out.
    hook,

    /// Not counted by `agentPresent`.
    pub fn listens(self: Kind) bool {
        return switch (self) {
            .agent => false,
            .notifier, .slot, .hook => true,
        };
    }

    /// What goes after the token in `auth`: nothing for an agent.
    pub fn authField(self: Kind) []const u8 {
        return switch (self) {
            .agent => "",
            .notifier => ",\"kind\":\"notifier\"",
            .slot => ",\"kind\":\"slot\"",
            .hook => ",\"kind\":\"hook\"",
        };
    }
};

/// Tokens are 32 random bytes, rendered as hex.
const token_bytes = 32;
pub const token_len = token_bytes * 2;

/// One in-flight request, owned by the connection thread that made it.
///
/// The app thread fills `response`, allocating any payload from `arena`,
/// then posts `done`. The connection thread writes the response and frees
/// the arena. Nothing else touches it.
pub const Pending = struct {
    alloc: Allocator,
    caller: Bus.Caller,
    request: rpc.Request,

    /// Snapshot of the verified session on this specific flow at submission.
    /// Only present for Web Debugger reads with a currently valid binding.
    web_session_generation: ?u64 = null,
    web_read_gate: ?WebReadGate = null,
    browser_deadline_ms: ?u64 = null,
    browser_interaction_approved: std.atomic.Value(bool) = .init(false),
    browser_execution_deadline_ms: std.atomic.Value(u64) = .init(0),
    browser_interaction_timed_out: std.atomic.Value(bool) = .init(false),
    // Published with a successful browser response before the done event.
    // Keeps that exact grant available through the final socket send.
    browser_reply_flow: ?*DebugFlow = null,

    /// A close-on-exec duplicate pins the original socket through cancel.
    /// Published under slots_mutex; held until the last Pending reference.
    web_send_fd: ?c_int = null,
    web_send_cancelled: std.atomic.Value(bool) = .init(false),

    /// Owns everything the request points at, so it stays valid for as long
    /// as either side still holds a reference.
    arena: std.heap.ArenaAllocator,

    response: ?wire.Response = null,

    /// Set once, by whichever `complete` counts. An event rather than a
    /// semaphore so that it can be waited on with a timeout: the
    /// connection thread looks up between waits to see whether its client
    /// is still there (task 1727, `awaitAnswer`).
    done: std.Io.Event = .unset,

    /// Guards against being answered twice. The app thread answers in the
    /// normal case and the server answers on shutdown, and both can happen
    /// at once; whichever gets here first is the one that counts.
    settled: std.atomic.Value(bool) = .init(false),

    /// Starts at one, for the connection thread that made it. A second is
    /// taken when it is handed to the app, and the app drops that one when
    /// it is done.
    ///
    /// Heap allocated and counted rather than left on the connection
    /// thread's stack: shutdown can answer a request early, and the
    /// connection thread would then return -- taking the stack frame with
    /// it -- while the app's mailbox still held a pointer to it.
    refs: std.atomic.Value(u8) = .init(1),

    /// Recheck after dispatch moved to the App thread. The transport also
    /// rechecks its slot gate before starting the reply.
    pub fn webSessionStillLive(self: *const Pending) bool {
        const check = self.web_read_gate orelse return true;
        return check.gate.allows(check.listener_id, check.terminal_id, check.epoch);
    }

    /// Take a reference before handing this to another thread.
    pub fn retain(self: *Pending) void {
        _ = self.refs.fetchAdd(1, .acq_rel);
    }

    /// Answer this request and wake whoever is waiting on it. Safe to call
    /// from either thread, and safe to call more than once.
    pub fn complete(self: *Pending, io: std.Io, response: wire.Response) void {
        _ = self.settle(io, response);
    }

    /// `complete`, saying whether this call was the one that counted: false
    /// when the request had already been answered, and then nothing here
    /// changed.
    pub fn settle(self: *Pending, io: std.Io, response: wire.Response) bool {
        if (self.settled.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return false;
        self.response = response;
        self.done.set(io);
        return true;
    }

    pub fn completeBrowserResult(self: *Pending, io: std.Io, flow: *DebugFlow, json: []const u8) void {
        if (self.settled.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        flow.retain();
        self.browser_reply_flow = flow;
        self.response = .{ .json = json };
        self.done.set(io);
    }

    /// Drop one reference. The last one out frees it.
    pub fn release(self: *Pending) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.browser_reply_flow) |flow| flow.release();
        if (comptime bounded_web_write) {
            if (self.web_send_fd) |fd| _ = std.c.close(fd);
        }
        const alloc = self.alloc;
        self.arena.deinit();
        alloc.destroy(self);
    }
};

pub const AcceptedWebHost = struct {
    listener_id: ListenerId,
    // Borrowed from the connection worker. Never close, retain or replace
    // this FD, or consume any bytes intended for either protocol.
    fd: c_int,
    decision_deadline_ms: u64,
    server: *Server,

    /// Connection-thread only. Async jobs must copy their evidence and use
    /// their own cancellation state rather than retain this offer.
    pub fn remainingMs(self: AcceptedWebHost) u64 {
        if (!self.server.running.load(.acquire) or self.server.managedListenerId() != self.listener_id)
            return 0;
        var peer: [1]std.c.pollfd = .{.{ .fd = self.fd, .events = 0, .revents = 0 }};
        if (std.c.poll(&peer, 1, 0) != 0) return 0;
        return self.decision_deadline_ms -| VerifiedWebHostMailbox.clockMs();
    }
};

/// Issued by the trusted native rendezvous after explicit user selection
/// and mutual peer verification on this stream. The approval deadline is
/// the original selection deadline, carried unchanged from the rendezvous.
pub const VerifiedWebHostProof = struct {
    /// Issued by the signature verifier, before parsing any host frame.
    role: enum { count, dom, attach },
    listener_id: ListenerId,
    fd: c_int,
    approval_deadline_ms: u64,
    // An owned provider reference. The admission receiver releases it
    // on every path, and the verified mailbox retains its own.
    hooks: VerifiedWebHostMailbox.Hooks,
};

pub const WebHostAdmission = union(enum) {
    /// Only a connection positively classified as ordinary may use MCP.
    ordinary,
    /// Includes an identified host with failing, missing or late proof.
    reject,
    verified: VerifiedWebHostProof,
};

/// Trusted Mac rendezvous. begin may inspect the borrowed FD and schedule
/// verification from owned kernel evidence. Both begin and poll return
/// promptly. Any rendezvous I/O must use separate storage from Web Host
/// frames. A pending job returns proof only after binding the trusted
/// selection and both peer checks to this FD and listener generation.
/// finish cancels the job and releases the connection thread's reference
/// without joining, even when a platform signature API is still in flight.
pub const WebHostVerifier = struct {
    context: *anyopaque,
    retain: *const fn (*anyopaque) void,
    release: *const fn (*anyopaque) void,
    begin: *const fn (*anyopaque, AcceptedWebHost) Start,

    pub const Start = union(enum) {
        ordinary,
        reject,
        pending: Job,
    };

    pub const Result = union(enum) {
        reject,
        verified: VerifiedWebHostProof,
    };

    pub const Job = struct {
        context: *anyopaque,
        // Only begin can classify ordinary MCP. A pending job has
        // consumed the host protocol choice even if verification fails.
        poll: *const fn (*anyopaque, AcceptedWebHost) ?Result,
        finish: *const fn (*anyopaque) void,
    };

    pub fn decide(self: WebHostVerifier, offered: AcceptedWebHost) WebHostAdmission {
        if (offered.remainingMs() == 0) return .reject;
        const job = switch (self.begin(self.context, offered)) {
            .ordinary => return .ordinary,
            .reject => return .reject,
            .pending => |job| job,
        };
        defer job.finish(job.context);
        while (true) {
            if (offered.remainingMs() == 0) return .reject;
            if (job.poll(job.context, offered)) |decision| return switch (decision) {
                .reject => .reject,
                .verified => |proof| .{ .verified = proof },
            };
            const wait_ms = @min(offered.remainingMs(), 10);
            if (wait_ms == 0) return .reject;
            std.Io.sleep(offered.server.io, .fromMilliseconds(@intCast(wait_ms)), .awake) catch return .reject;
        }
    }
};

/// How a request reaches the app thread. A callback rather than a direct
/// dependency on `App`, so this file stays testable and the import graph
/// stays one-way.
///
/// The callback is handed one reference and owns it. Whoever ends up
/// answering the request -- the callback itself, or whatever it passes the
/// pointer along to -- must call `Pending.release` exactly once when it is
/// finished. Answering it is not enough: the connection thread may still be
/// reading from it.
pub const Submit = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, pending: *Pending) void,

    /// Tell the person that an agent was turned away because every slot is
    /// taken.
    ///
    /// **Separate from `func` because there is no `Pending` to carry it.** A
    /// refused connection never handshakes, so it has no `Caller`, no
    /// terminal and no session -- everything `Pending` is built out of. The
    /// one thing left is to say it to the person, and the person is not in
    /// any particular terminal from this side of the socket.
    ///
    /// Optional so tests and any other embedder can leave it out.
    full: ?*const fn (ctx: *anyopaque, in_use: usize) void = null,

    /// An agent's connection from a terminal has closed (task 1668). Called
    /// on the connection's own thread, after the slot no longer names the
    /// terminal, so `agentPresent` already answers without it. **Nothing
    /// else would notice**: who is connected is otherwise looked at only
    /// when a watched screen reports, and an agent whose MCP server died
    /// while its screen stayed still would never be looked at again.
    ///
    /// Optional so tests and any other embedder can leave it out.
    agent_gone: ?*const fn (ctx: *anyopaque) void = null,

    /// Optional internal observer for a trusted launch verifier. Called on
    /// the connection thread outside slots_mutex. Return true only after
    /// registering the exact observation. A failed registration gets no end
    /// event. Callbacks must be nonblocking; this is not session evidence.
    authenticated_flow: ?*const fn (ctx: *anyopaque, flow: AuthenticatedFlow) bool = null,

    /// Paired with a successful observation. Can run on a connection,
    /// session-invalidation or teardown thread, outside slots_mutex. It
    /// must be nonblocking and handle different flow IDs independently.
    authenticated_flow_end: ?*const fn (ctx: *anyopaque, ended: AuthenticatedFlowEnd) void = null,
    authenticated_flow_ctx: ?*anyopaque = null,

    /// Publication after successful registration under slots_mutex.
    /// Runs outside the lock; an end can win before this notification.
    authenticated_flow_ready: ?*const fn (*anyopaque, AuthenticatedFlow) void = null,

    /// Called with slots_mutex held. It may take the App launch mutex;
    /// App code must release that mutex before touching Server.
    verified_session_gate: ?VerifiedSessionGate = null,

    /// Dedicated authenticated host ingress. The callback consumes the
    /// event reference even when it returns false.
    verified_web_host_event: ?*const fn (*anyopaque, VerifiedWebHostEvent) bool = null,

    /// macOS trusted bootstrap only. Bind the user's instance selection
    /// and mutually verified peer identity to the actual borrowed FD and
    /// current listener. Run outside Server locks; return by the decision
    /// deadline and honor shutdown. Use a bounded verification path and
    /// never classify from an MCP token, pathname or peer-supplied identity.
    web_host_admission: ?*const fn (*anyopaque, AcceptedWebHost) WebHostAdmission = null,

    fn call(self: Submit, pending: *Pending) void {
        self.func(self.ctx, pending);
    }

    fn callFull(self: Submit, in_use: usize) void {
        if (self.full) |f| f(self.ctx, in_use);
    }

    fn callAgentGone(self: Submit) void {
        if (self.agent_gone) |f| f(self.ctx);
    }

    fn callAuthenticatedFlowEnd(self: Submit, ended: AuthenticatedFlowEnd) void {
        if (self.authenticated_flow_end) |notify| notify(self.authenticated_flow_ctx orelse self.ctx, ended);
    }
};

alloc: Allocator,
io: std.Io,
submit: Submit,

/// Tests can force the unavailable transport path without a Windows runner.
web_write_supported: bool = bounded_web_write,
after_web_write: if (builtin.is_test) ?*const fn (*anyopaque) void else void =
    if (builtin.is_test) null else {},

/// How to reach this server, owned here. A filesystem path on POSIX and a
/// `\\.\pipe\` name on Windows; the string is passed around and handed to
/// clients through `GHOSTTY_POLTER_SOCKET` without either side needing to
/// know which of the two it is holding. See `transport.zig`.
path: []u8,
listener: transport.Listener,

/// Token to caller. Written by the app thread when a surface starts or a
/// plugin is spawned, read by connection threads, hence the lock.
///
/// **Both kinds of caller live in one map on purpose.** A token is a token;
/// what it stands for is the value, and there is exactly one place that
/// turns bytes on a socket into an identity. Two maps would be two
/// handshake paths, and the second one is where the check gets forgotten.
///
/// The key is owned here. So is everything inside a plugin value -- its key
/// and its declared calls -- because the manifest arena those came out of
/// is rebuilt every time the plugin directories are read.
tokens: std.StringHashMapUnmanaged(Bus.Caller) = .empty,
tokens_mutex: std.Io.Mutex = .init,

/// Requests handed to the app thread and not yet answered.
///
/// The wait for an answer is unbounded on purpose -- a timeout would mean
/// racing the app thread and sometimes reporting a failure for work that
/// then succeeds anyway. Instead every waiter is reachable from here, so
/// shutdown can answer them all and nothing is left blocked.
inflight: std.ArrayListUnmanaged(*Pending) = .empty,
inflight_mutex: std.Io.Mutex = .init,

listen_thread: ?std.Thread = null,
running: std.atomic.Value(bool) = .init(false),

/// Live connections, so shutdown can reach them.
///
/// A detached thread would outlive the server and go on dereferencing it
/// after `deinit` had freed everything. These are joined instead, and the
/// fixed size doubles as a cap: without one, anything that can reach the
/// socket could spawn threads until the process ran out.
/// Allocated once at `init` and never resized: a connection thread holds an
/// index into it, so growing it under them would move the memory they are
/// using. Changing the setting takes effect the next time the socket opens.
slots: []Slot,
slots_mutex: std.Io.Mutex = .init,
listener_id: ?ListenerId = null,

/// Current verified sessions by terminal, serialized with the connection
/// slots. Terminal authentication and agent hooks never update this map.
verified_sessions: std.AutoHashMapUnmanaged(Bus.Id, VerifiedSession) = .empty,

/// The last round handed out (`agentRound`), under `slots_mutex`. One
/// count for every terminal, so a round is never anybody else's.
rounds: u64 = 0,

/// Whether the person has been told this time that every slot is taken,
/// and how often it has happened since (task 1731). The accept loop's alone:
/// a refusal and a slot claimed both happen there.
full: FullGate = .{},

/// Whether the listening socket has been closed. `stop` closes it to
/// unblock accept, and `deinit` closes it when the server never started;
/// without this flag the two paths close it twice.
listener_closed: bool = false,

pub const InitError = error{
    UnixSocketsUnavailable,
} || Allocator.Error || transport.impl.BindError;

/// Start listening.
pub fn init(
    alloc: Allocator,
    io: std.Io,
    path: []const u8,
    submit: Submit,
    max_connections: usize,
) InitError!Server {
    if (!transport.available) return error.UnixSocketsUnavailable;

    // Clamped rather than rejected: a config value out of range should not
    // be the difference between "the agent socket is open" and "it is not",
    // and a user who wrote 0 meant something, but not "refuse everything".
    const slot_count = slotCount(max_connections);

    const owned = try alloc.dupe(u8, path);
    errdefer alloc.free(owned);

    const slots = try alloc.alloc(Slot, slot_count);
    errdefer alloc.free(slots);
    @memset(slots, .{});

    var listener = try transport.bind(alloc, io, owned);
    errdefer listener.deinit(io);

    // Note there is no chmod here. Socket file permissions are not
    // enforced uniformly across the systems Ghostty runs on, so treating
    // them as the boundary would be a false comfort. The token is the
    // boundary: 32 bytes of fresh entropy per terminal, compared in
    // constant time, and never guessable from anything the caller can see.

    return .{
        .alloc = alloc,
        .io = io,
        .submit = submit,
        .path = owned,
        .listener = listener,
        .slots = slots,
    };
}

pub fn deinit(self: *Server) void {
    self.stop();

    var it = self.tokens.iterator();
    while (it.next()) |kv| {
        self.alloc.free(kv.key_ptr.*);
        freeCaller(self.alloc, kv.value_ptr.*);
    }
    self.tokens.deinit(self.alloc);
    self.inflight.deinit(self.alloc);
    self.verified_sessions.deinit(self.alloc);

    self.closeListener();
    transport.unlink(self.io, self.path);
    self.alloc.free(self.path);
    self.alloc.free(self.slots);
    self.* = undefined;
}

pub fn start(self: *Server) (std.Thread.SpawnError || error{ListenerIdExhausted})!void {
    std.debug.assert(self.listen_thread == null);
    const id = nextWebIdentity(ListenerId) orelse return error.ListenerIdExhausted;
    self.setListenerId(id);
    self.running.store(true, .release);
    errdefer {
        self.running.store(false, .release);
        self.setListenerId(null);
    }
    self.listen_thread = try std.Thread.spawn(.{}, listenMain, .{self});
}

fn setListenerId(self: *Server, id: ?ListenerId) void {
    var ended: AuthenticatedFlowEnds = .{};
    defer ended.deliver(self.submit);
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    if (self.listener_id != id) {
        for (self.slots) |*slot| ended.add(FlowObservation.end(slot, .listener_retired));
        self.listener_id = id;
    }
}

/// Snapshot for an App-managed direct launch on this listener instance.
pub fn managedListenerId(self: *Server) ?ListenerId {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    return self.listener_id;
}

pub fn stop(self: *Server) void {
    self.setListenerId(null);
    self.running.store(false, .release);

    if (self.listen_thread) |t| {
        // **Waking is not the same as closing, and only one platform can
        // treat it as such.** On POSIX closing the listener is what breaks
        // `accept`, and `wake` does exactly that. On Windows a close under
        // a pending accept is the very pattern that panics inside the
        // standard library, so `wake` knocks on the pipe as an ordinary
        // client instead and leaves the listener alive for `deinit`.
        // `wake_releases` says which of the two happened, so neither path
        // gives the listener back twice.
        self.listener.wake(self.io);
        if (transport.Listener.wake_releases) self.listener_closed = true;
        t.join();
        self.listen_thread = null;
    }

    // Answer everything still waiting, then close and join every
    // connection. Both are needed: answering releases a thread waiting for
    // an answer, and closing the socket releases one parked in read.
    self.failInflight();
    self.stopConnections();
}

fn closeListener(self: *Server) void {
    if (self.listener_closed) return;
    self.listener_closed = true;
    self.listener.deinit(self.io);
}

fn failInflight(self: *Server) void {
    self.inflight_mutex.lockUncancelable(self.io);
    defer self.inflight_mutex.unlock(self.io);

    for (self.inflight.items) |p| p.complete(self.io, .{ .failed = .{
        .code = "ShuttingDown",
        .message = "the terminal is going away",
    } });
    self.inflight.clearRetainingCapacity();
}

fn trackInflight(self: *Server, p: *Pending) Allocator.Error!void {
    self.inflight_mutex.lockUncancelable(self.io);
    defer self.inflight_mutex.unlock(self.io);
    try self.inflight.append(self.alloc, p);
}

fn untrackInflight(self: *Server, p: *Pending) void {
    self.inflight_mutex.lockUncancelable(self.io);
    defer self.inflight_mutex.unlock(self.io);

    for (self.inflight.items, 0..) |item, i| {
        if (item == p) {
            _ = self.inflight.swapRemove(i);
            return;
        }
    }
}

/// Mint a token for a terminal, to be put in its pty environment.
///
/// Called on the app thread as a surface starts. The returned slice is
/// owned by the server and is freed by `revokeTokens` or `deinit`, so a
/// caller that needs to keep it must copy it first.
pub fn issueToken(self: *Server, id: Bus.Id) Allocator.Error![]const u8 {
    return self.mint(.{ .terminal = id });
}

/// Mint a token for a plugin, to be put in the hello line it is greeted
/// with.
///
/// The plugin gets the same socket, the same first line and the same
/// vocabulary an agent gets. That is the whole design: there is no
/// plugin-shaped tool surface to keep in step with the agent-shaped one,
/// because there is only one surface. What differs is what the *identity*
/// can do, and that is decided by `rpc.authorize`, not here.
///
/// `calls` is `wants.calls` from the manifest. It is copied, because the
/// arena it came from is thrown away and rebuilt whenever the plugin
/// directories are read -- which happens while plugins are running.
pub fn issuePluginToken(
    self: *Server,
    key: []const u8,
    calls: []const []const u8,
) Allocator.Error![]const u8 {
    const owned_key = try self.alloc.dupe(u8, key);
    errdefer self.alloc.free(owned_key);

    const owned_calls = try self.alloc.alloc([]const u8, calls.len);
    var made: usize = 0;
    errdefer {
        for (owned_calls[0..made]) |c| self.alloc.free(c);
        self.alloc.free(owned_calls);
    }
    for (calls, owned_calls) |src, *dst| {
        dst.* = try self.alloc.dupe(u8, src);
        made += 1;
    }

    return self.mint(.{ .plugin = .{ .key = owned_key, .calls = owned_calls } });
}

/// Forget a plugin's tokens, so a socket held open past the plugin's life
/// cannot go on acting as it.
pub fn revokePluginTokens(self: *Server, key: []const u8) void {
    self.tokens_mutex.lockUncancelable(self.io);
    defer self.tokens_mutex.unlock(self.io);

    var stale: std.ArrayListUnmanaged([]const u8) = .empty;
    defer stale.deinit(self.alloc);

    var it = self.tokens.iterator();
    while (it.next()) |kv| {
        const p = switch (kv.value_ptr.*) {
            .plugin => |p| p,
            .terminal => continue,
        };
        if (std.mem.eql(u8, p.key, key)) stale.append(self.alloc, kv.key_ptr.*) catch {};
    }

    for (stale.items) |k| {
        if (self.tokens.fetchRemove(k)) |kv| {
            self.alloc.free(kv.key);
            freeCaller(self.alloc, kv.value);
        }
    }
}

fn freeCaller(alloc: Allocator, caller: Bus.Caller) void {
    switch (caller) {
        .terminal => {},
        .plugin => |p| {
            alloc.free(p.key);
            for (p.calls) |c| alloc.free(c);
            alloc.free(p.calls);
        },
    }
}

/// The shared half of both token paths: fresh entropy, hex, and one entry
/// in the one map.
///
/// **`caller` is taken over.** Whatever it owns is freed by
/// `revokePluginTokens` or `deinit`, including on the failure path here --
/// a caller that hands over a heap-allocated identity must never write a
/// `defer` for it.
fn mint(self: *Server, caller: Bus.Caller) Allocator.Error![]const u8 {
    errdefer freeCaller(self.alloc, caller);
    var raw: [token_bytes]u8 = undefined;

    // Fresh entropy from the OS. Falling back to the process-local
    // generator is better than refusing to start, and it is still a
    // cryptographic generator -- just one seeded earlier.
    self.io.randomSecure(&raw) catch |err| {
        log.warn("poltergeist: no fresh entropy for a token, falling back err={}", .{err});
        self.io.random(&raw);
    };

    const hex = try self.alloc.alloc(u8, token_len);
    errdefer self.alloc.free(hex);
    _ = std.fmt.bufPrint(hex, "{x}", .{&raw}) catch unreachable;

    self.tokens_mutex.lockUncancelable(self.io);
    defer self.tokens_mutex.unlock(self.io);
    try self.tokens.put(self.alloc, hex, caller);

    return hex;
}

/// Forget a terminal's token, so a socket held open past the terminal's
/// life cannot go on acting as it.
pub fn revokeTokens(self: *Server, id: Bus.Id) void {
    self.tokens_mutex.lockUncancelable(self.io);
    defer self.tokens_mutex.unlock(self.io);

    var stale: std.ArrayListUnmanaged([]const u8) = .empty;
    defer stale.deinit(self.alloc);

    var it = self.tokens.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.isTerminal(id)) stale.append(self.alloc, kv.key_ptr.*) catch {};
    }

    for (stale.items) |k| {
        if (self.tokens.fetchRemove(k)) |kv| {
            self.alloc.free(kv.key);
            freeCaller(self.alloc, kv.value);
        }
    }
}

/// Which caller a token belongs to, if any.
///
/// A terminal or a plugin. What it will never be is a *claim*: the caller
/// does not say who it is, it holds a secret this process issued, and this
/// is where the secret is turned into an identity. A plugin therefore
/// cannot name a terminal, because there is nowhere in the protocol for it
/// to name one.
fn authenticate(self: *Server, token: []const u8) ?Bus.Caller {
    if (token.len != token_len) return null;

    self.tokens_mutex.lockUncancelable(self.io);
    defer self.tokens_mutex.unlock(self.io);

    // Constant time against every issued token. The threat here is small --
    // a local socket with owner-only permissions -- but comparing in
    // constant time costs nothing at this scale.
    var found: ?Bus.Caller = null;
    var it = self.tokens.iterator();
    while (it.next()) |kv| {
        const match = std.crypto.timing_safe.eql(
            [token_len]u8,
            kv.key_ptr.*[0..token_len].*,
            token[0..token_len].*,
        );
        if (match) found = kv.value_ptr.*;
    }
    return found;
}

fn listenMain(self: *Server) void {
    while (self.running.load(.acquire)) {
        const stream = self.listener.accept(self.io) catch |err| {
            if (!self.running.load(.acquire)) return;

            // Running out of descriptors or memory is temporary. Returning
            // here would end the accept loop for good while the socket file
            // and the tokens stayed in place, so every later connection
            // would hang with nothing in the log to explain it.
            switch (err) {
                error.ProcessFdQuotaExceeded,
                error.SystemFdQuotaExceeded,
                error.SystemResources,
                error.ConnectionAborted,
                => {
                    log.warn("poltergeist: accept failed, retrying err={}", .{err});
                    self.reapFinished();
                    continue;
                },
                else => {
                    log.warn("poltergeist: accept failed, stopping err={}", .{err});
                    return;
                },
            }
        };

        self.reapFinished();

        const index = self.claimSlot(stream) orelse {
            // # Why this writes a line before closing
            //
            // This used to be `log.warn` and a close, and `GHOSTTY_LOG` is
            // unset for almost everybody who will ever hit it -- so the
            // measured result was an agent CLI showing `CONNECTION_CLOSED`
            // and nothing anywhere saying why. It took reading this
            // constant out of the source to find out, and until then the
            // only visible fact was "every terminal opened from now on has
            // no tools".
            //
            // `cli/mcp.zig::complain` already made this argument for the
            // other refusal on this path -- *"a diagnostic that was written
            // and then thrown away costs more than none, because its author
            // believes the user has been told"* -- and fixed only its own
            // half. **This is the same path and the same lesson, one file
            // over, and this half did not get it.**
            //
            // The client cannot be told by any other means: it has no slot,
            // so it has no session to be answered in. One line on the socket
            // before it goes is the whole of the channel.
            self.refuseFull(stream);
            stream.close(self.io);

            // Said once while the slots stay full, and logged at most once a
            // minute with how many were turned away (task 1731). Every
            // short-lived client -- a hook event, a status line refresh --
            // connects afresh, so a full table turns away dozens a minute,
            // and a line for each filled a terminal and the log with the
            // same sentence.
            const said = self.full.refused(self.monotonicMs());
            if (said.log) |n| log.warn(
                "poltergeist: refusing an agent, all {d} slots are in use ({d} turned away since the last line)",
                .{ self.slots.len, n },
            );

            // The person who just started an agent is looking at a terminal
            // that quietly has no tools, and the line above goes to a log
            // almost nobody has turned on.
            if (said.alert) self.submit.callFull(self.slots.len);
            continue;
        };

        // A slot was free: whatever ran out before has ended, and running
        // out again is news again.
        if (self.full.room()) |n| log.info(
            "poltergeist: a slot is free again; {d} connection(s) were turned away while all were in use",
            .{n},
        );

        const thread = std.Thread.spawn(
            .{},
            connectionMain,
            .{ self, index },
        ) catch |err| {
            log.warn("poltergeist: could not serve connection err={}", .{err});
            self.releaseSlot(index);
            stream.close(self.io);
            continue;
        };

        self.slots_mutex.lockUncancelable(self.io);
        self.slots[index].thread = thread;
        self.slots_mutex.unlock(self.io);
    }
}

/// Join and clear any connection whose thread has finished.
fn reapFinished(self: *Server) void {
    for (0..self.slots.len) |i| {
        self.slots_mutex.lockUncancelable(self.io);
        const done = self.slots[i].thread != null and
            self.slots[i].finished.load(.acquire);
        const thread = if (done) self.slots[i].thread else null;

        self.slots_mutex.unlock(self.io);

        if (thread) |t| {
            t.join();
            self.releaseSlot(i);
        }
    }
}

fn monotonicMs(self: *Server) i64 {
    return std.Io.Clock.Timestamp.now(self.io, .awake).raw.toMilliseconds();
}

/// What to do about a connection turned away because every slot is taken
/// (task 1731): tell the person once per time it fills, and log at most
/// once a minute with how many were turned away.
///
/// **Once per time it fills, not once a minute.** The person can do the
/// same thing about the first refusal as about the hundredth -- close a
/// terminal, raise the setting -- and the hundredth line hides everything
/// else in the terminal it lands in. It is said again only after a slot
/// has been free in between (`room`), which is a new time of running out.
pub const FullGate = struct {
    said: bool = false,
    /// Turned away since the last log line.
    unlogged: u64 = 0,
    /// Turned away since it last filled, for the line when it empties.
    since_full: u64 = 0,
    last_log_ms: ?i64 = null,

    pub const log_every_ms = 60 * 1000;

    pub const Verdict = struct {
        /// Tell the person: the first refusal since a slot was last free.
        alert: bool,
        /// Write the log line, with this many turned away since the last.
        log: ?u64,
    };

    pub fn refused(self: *FullGate, now_ms: i64) Verdict {
        self.unlogged += 1;
        self.since_full += 1;
        const alert = !self.said;
        self.said = true;
        const due = if (self.last_log_ms) |last| now_ms - last >= log_every_ms else true;
        if (!due) return .{ .alert = alert, .log = null };
        const n = self.unlogged;
        self.unlogged = 0;
        self.last_log_ms = now_ms;
        return .{ .alert = alert, .log = n };
    }

    /// A connection got a slot. How many were turned away while none was
    /// free, when any were; null when the slots had not filled.
    pub fn room(self: *FullGate) ?u64 {
        if (!self.said) return null;
        const n = self.since_full;
        self.* = .{};
        return n;
    }
};

fn claimSlot(self: *Server, stream: transport.Conn) ?usize {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);

    for (0..self.slots.len) |i| {
        if (!self.slots[i].occupied) {
            self.slots[i] = .{ .occupied = true, .stream = stream };
            return i;
        }
    }
    return null;
}

/// Whether a terminal has an agent listening in it right now.
///
/// **A live connection, not a connection that once happened.** An agent's
/// sidecar connects when the agent CLI starts it and the connection lasts
/// as long as the agent does, so this goes false by itself when the agent
/// exits -- there is no mark for anybody to remember to clear, and a shell
/// left behind in that terminal cannot inherit one.
///
/// **What it is evidence of.** A bare shell has no way to be here: reaching
/// this requires having connected to the socket and passed the handshake
/// with the token issued to that surface. It is the one signal about who is
/// on the other end that the other end cannot fake. The alternatives were
/// checked and each fails: the bus registers a terminal on a *keypress*, so
/// an entry proves nothing; every surface gets the socket and token in its
/// environment, shells included; and bracketed-paste mode is a mode a shell
/// may well set.
///
/// ⚠️ **There is a window.** An agent whose sidecar has not finished its
/// handshake answers false, and looks exactly like a bare shell. Whoever
/// acts on a false has to say so -- see the wording in `rpc.zig`.
pub fn agentPresent(self: *Server, id: Bus.Id) bool {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);

    for (0..self.slots.len) |i| {
        // A plugin connection carries no surface, so there is nothing here
        // it could be mistaken for.
        const caller = self.slots[i].caller orelse continue;
        // A connection that only waits to be told things may outlive its
        // client by a whole wait (`Kind`).
        if (self.slots[i].listens) continue;
        switch (caller) {
            .terminal => |tid| if (tid == id) return true,
            .plugin => {},
        }
    }
    return false;
}

/// Which time an agent has been connected from terminal `id`: a number
/// that stays the same for as long as an agent's connection is open there,
/// and is a new one when an agent connects to a terminal none is connected
/// from (task 1829). 0 when none is connected.
///
/// **What tells one agent from the next when nothing else does.** An agent
/// the bus does not watch -- one refused a project's supervisor's pane --
/// leaves no `left` behind when it exits, and a CLI resumed into the same
/// session says the same session id: the next agent there read exactly like
/// the one before, and was never judged (`Projects.SeatJudged`). An agent
/// holds the connection its tool calls use from start to exit; one that
/// listens, or a hook saying one thing, is not counted, as in `agentPresent`.
pub fn agentRound(self: *Server, id: Bus.Id) u64 {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    return self.liveRound(id);
}

/// `agentRound`'s answer, under `slots_mutex`.
fn liveRound(self: *const Server, id: Bus.Id) u64 {
    for (self.slots) |s| {
        if (s.round == 0) continue;
        const caller = s.caller orelse continue;
        switch (caller) {
            .terminal => |tid| if (tid == id) return s.round,
            .plugin => {},
        }
    }
    return 0;
}

/// The round for an agent's connection from `id` just made, under
/// `slots_mutex`: the one already open there, or a new one.
fn roundFor(self: *Server, id: Bus.Id) u64 {
    const open = self.liveRound(id);
    if (open != 0) return open;
    self.rounds += 1;
    return self.rounds;
}

/// Internal entry point for the trusted launch verifier after it has proved
/// the CLI session. Null is only for a terminal with no entry. Rotation
/// presents the live epoch; restarting after explicit invalidation presents
/// the cursor returned by invalidateVerifiedSession. No RPC calls this.
pub fn registerVerifiedSession(
    self: *Server,
    listener_id: ListenerId,
    terminal_id: Bus.Id,
    previous: ?SessionEpoch,
) Allocator.Error!?SessionEpoch {
    var ended: AuthenticatedFlowEnds = .{};
    defer ended.deliver(self.submit);
    var cancels: WebSendCancels = .{};
    defer cancels.run();
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    if (self.listener_id != listener_id) return null;
    if (terminal_id == 0 or terminal_id == Bus.not_a_terminal) return null;
    const current = self.verified_sessions.get(terminal_id);
    const last_epoch: ?SessionEpoch = if (current) |session| session.epoch else null;
    if (last_epoch != previous) return null;
    const epoch = nextWebIdentity(SessionEpoch) orelse return null;
    try self.verified_sessions.put(self.alloc, terminal_id, .{ .epoch = epoch });
    if (previous) |old| self.invalidateWebReads(terminal_id, old, &cancels, &ended);
    return epoch;
}

/// Internal entry point for an independently verified process/flow relation.
/// The verifier must capture connection_id for the actual stream it proved,
/// and keep that ID across deferred work. A slot number or caller ID alone
/// can never be used to bind a stream.
pub fn bindVerifiedConnection(
    self: *Server,
    listener_id: ListenerId,
    connection_id: ConnectionId,
    terminal_id: Bus.Id,
    epoch: SessionEpoch,
) bool {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    if (self.listener_id != listener_id or self.activeSessionEpoch(terminal_id) != epoch) return false;
    for (self.slots) |*slot| {
        if (slot.connection_id != connection_id) continue;
        const caller = slot.caller orelse return false;
        if (slot.listens or caller.terminalId() != terminal_id) return false;
        return bindSlotEpoch(slot, epoch);
    }
    return false;
}

fn bindSlotEpoch(slot: *Slot, epoch: SessionEpoch) bool {
    if (slot.session_epoch) |bound| return bound == epoch;
    slot.session_epoch = epoch;
    return true;
}

pub const ObservedEpochBind = enum { bound, no_live_epoch, rejected };

/// Reuse an epoch only if a verified original flow still carries it at
/// the instant the destination slot is bound. EOF takes the same lock.
pub fn bindObservedSessionConnection(
    self: *Server,
    listener_id: ListenerId,
    connection_id: ConnectionId,
    terminal_id: Bus.Id,
    epoch: SessionEpoch,
) ObservedEpochBind {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    if (!self.observedSessionLiveLocked(listener_id, terminal_id, epoch)) return .no_live_epoch;
    for (self.slots) |*slot| {
        if (slot.connection_id != connection_id) continue;
        if (observedTerminal(slot, listener_id, terminal_id) and bindSlotEpoch(slot, epoch)) return .bound;
        return .rejected;
    }
    return .rejected;
}

/// Read-only gate for a result from the original successful observation.
pub fn observedConnectionLive(
    self: *Server,
    listener_id: ListenerId,
    connection_id: ConnectionId,
    terminal_id: Bus.Id,
    unbound_only: bool,
) bool {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    if (self.listener_id != listener_id) return false;
    for (self.slots) |*slot| {
        if (slot.connection_id != connection_id) continue;
        return (!unbound_only or slot.session_epoch == null) and observedTerminal(slot, listener_id, terminal_id);
    }
    return false;
}

/// Pins the exact observed stream for a Mac evidence job. The job owns the
/// duplicate, while the original slot still governs cancellation and binding.
pub fn duplicateObservedMacStream(self: *Server, flow: AuthenticatedFlow) ?c_int {
    if (comptime builtin.os.tag != .macos) return null;
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    if (self.listener_id != flow.listener_id) return null;
    for (self.slots) |*slot| {
        if (slot.connection_id != flow.id) continue;
        if (!observedTerminal(slot, flow.listener_id, flow.terminal_id)) return null;
        const stream = slot.stream orelse return null;
        const fd = std.c.fcntl(stream.socket.handle, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
        return if (fd < 0) null else fd;
    }
    return null;
}

/// Commit only to the original successfully observed connection. No other
/// slot on the terminal can inherit this proof or its epoch.
pub fn bindVerifiedManagedMcpFlow(self: *Server, flow: ManagedMcpFlow, epoch: SessionEpoch) bool {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    if (self.listener_id != flow.listener_id or self.activeSessionEpoch(flow.terminal_id) != epoch) return false;
    const gate = self.submit.verified_session_gate orelse return false;
    if (!gate.allows(flow.listener_id, flow.terminal_id, epoch)) return false;
    for (self.slots) |*slot| {
        if (slot.connection_id != flow.id) continue;
        if (slot.stream == null or slot.session_epoch != null or
            !observedTerminal(slot, flow.listener_id, flow.terminal_id)) return false;
        return bindSlotEpoch(slot, epoch);
    }
    return false;
}

fn observedTerminal(slot: *const Slot, listener_id: ListenerId, terminal_id: Bus.Id) bool {
    const observation = slot.flow_observation orelse return false;
    const caller = slot.caller orelse return false;
    return !slot.listens and slot.connection_id != null and caller.terminalId() == terminal_id and
        observation.listener_id == listener_id and observation.registered and observation.ended_while_registering == null;
}

/// Verify at least one original observed flow still carries this epoch.
/// Catch slot teardown before its asynchronous end callback is consumed.
pub fn observedSessionLive(self: *Server, listener_id: ListenerId, terminal_id: Bus.Id, epoch: SessionEpoch) bool {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    return self.observedSessionLiveLocked(listener_id, terminal_id, epoch);
}

fn observedSessionLiveLocked(self: *Server, listener_id: ListenerId, terminal_id: Bus.Id, epoch: SessionEpoch) bool {
    if (self.listener_id != listener_id or self.activeSessionEpoch(terminal_id) != epoch) return false;
    for (self.slots) |*slot| {
        if (slot.session_epoch == epoch and observedTerminal(slot, listener_id, terminal_id)) return true;
    }
    return false;
}

/// A verified session ended. Late callbacks for an older epoch do nothing.
/// The returned inactive cursor is required to register a fresh session.
pub fn invalidateVerifiedSession(
    self: *Server,
    listener_id: ListenerId,
    terminal_id: Bus.Id,
    epoch: SessionEpoch,
) ?SessionEpoch {
    var ended: AuthenticatedFlowEnds = .{};
    defer ended.deliver(self.submit);
    var cancels: WebSendCancels = .{};
    defer cancels.run();
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    if (self.listener_id != listener_id) return null;
    const session = self.verified_sessions.getPtr(terminal_id) orelse return null;
    if (!session.active or session.epoch != epoch) return null;
    session.active = false;
    self.invalidateWebReads(terminal_id, epoch, &cancels, &ended);
    const cursor = nextWebIdentity(SessionEpoch) orelse return null;
    session.epoch = cursor;
    return cursor;
}

/// Capture original sockets under slots_mutex, then shut them down outside
/// that lock. The duplicate pins the socket even after the slot is reaped.
const WebSendCancels = struct {
    pending: [limit_max_connections]*Pending = undefined,
    len: usize = 0,

    fn add(self: *WebSendCancels, request: *Pending) void {
        request.web_send_cancelled.store(true, .release);
        request.retain();
        self.pending[self.len] = request;
        self.len += 1;
    }

    fn run(self: *const WebSendCancels) void {
        for (self.pending[0..self.len]) |request| {
            if (request.web_send_fd) |fd| stopWebSocket(fd);
            request.release();
        }
    }
};

fn invalidateWebReads(
    self: *Server,
    terminal_id: Bus.Id,
    epoch: SessionEpoch,
    cancels: *WebSendCancels,
    ended: *AuthenticatedFlowEnds,
) void {
    for (self.slots) |*slot| {
        const caller = slot.caller orelse continue;
        if (caller.terminalId() != terminal_id or slot.session_epoch != epoch) continue;
        ended.add(FlowObservation.end(slot, .session_invalidated));
        const pending = slot.web_read orelse continue;
        pending.complete(self.io, web_session_unauthorized);
        if (slot.web_sending) cancels.add(pending);
    }
}

/// Requires slots_mutex. Keep the most recent epoch even after invalidation
/// so a delayed first-registration callback cannot recreate the session.
fn activeSessionEpoch(self: *const Server, terminal_id: Bus.Id) ?SessionEpoch {
    const session = self.verified_sessions.get(terminal_id) orelse return null;
    if (!session.active) return null;
    if (self.submit.verified_session_gate) |gate| {
        const listener_id = self.listener_id orelse return null;
        if (!gate.allows(listener_id, terminal_id, session.epoch)) return null;
    }
    return session.epoch;
}

const web_session_unauthorized: wire.Response = .{ .json = "{\"status\":\"unauthorized\"}" };

/// Requires slots_mutex. The epoch in an invalidated slot is a tombstone,
/// not authorization.
fn currentWebEpoch(self: *const Server, slot: *const Slot) ?SessionEpoch {
    if (self.listener_id == null or slot.connection_id == null) return null;
    const epoch = slot.session_epoch orelse return null;
    const caller = slot.caller orelse return null;
    const terminal_id = caller.terminalId() orelse return null;
    return if (self.activeSessionEpoch(terminal_id) == epoch) epoch else null;
}

fn beginWebRead(self: *Server, index: usize, pending: *Pending) void {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    const slot = &self.slots[index];
    const epoch = self.currentWebEpoch(slot) orelse return;
    pending.web_session_generation = @intFromEnum(epoch);
    if (self.submit.verified_session_gate) |gate| pending.web_read_gate = .{
        .gate = gate,
        .listener_id = self.listener_id.?,
        .terminal_id = pending.caller.terminalId().?,
        .epoch = epoch,
    };
    slot.web_read = pending;
}

/// Register a cancellable send before any bytes can reach the socket.
/// Invalidation either wins this gate or shuts down the pinned socket.
fn beginWebSend(self: *Server, index: usize, pending: *Pending) bool {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    const slot = &self.slots[index];
    if (slot.web_read != pending or pending.web_send_fd == null) return false;
    const epoch = self.currentWebEpoch(slot) orelse return false;
    if (pending.web_session_generation != @intFromEnum(epoch)) return false;
    slot.web_sending = true;
    return true;
}

fn webResponseForSend(self: *Server, index: usize, pending: *Pending) ?wire.Response {
    if (!self.beginWebSend(index, pending)) return web_session_unauthorized;
    return pending.response;
}

/// The final write and revocation race for ownership of the slot entry.
/// If cancellation marked it first, this connection must leave its
/// receive loop even if the final send happened to succeed.
fn endWebRead(self: *Server, index: usize, pending: *Pending) error{WebWriteCancelled}!void {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    const slot = &self.slots[index];
    std.debug.assert(slot.web_read == pending);
    slot.web_read = null;
    slot.web_sending = false;
    if (pending.web_send_cancelled.load(.acquire)) return error.WebWriteCancelled;
}

// The Windows std.Io named-pipe writer has no bounded per-write cancellation
// contract. Raw overlapped writes would also need a proven completion/reap
// path. Send only a structured unsupported error on such transports.
const bounded_web_write = switch (builtin.os.tag) {
    .macos, .linux => true,
    else => false,
};
const web_write_budget_ms = 250;
const web_send_flags = if (bounded_web_write) std.c.MSG.DONTWAIT | std.c.MSG.NOSIGNAL else 0;

/// Owned event posted by the verified accepted-stream owner. Neither the
/// document nor this event is a normal MCP request.
pub const VerifiedWebHostOpen = struct {
    mailbox: *VerifiedWebHostMailbox,
    document: [128]u8 = undefined,
    document_len: usize,

    pub fn reject(self: VerifiedWebHostOpen) void {
        self.mailbox.retire();
        self.mailbox.release();
    }
};

/// Called only from the authenticated connection worker, which retains its
/// own mailbox reference and is joined during listener teardown. No normal
/// handshake or token-authenticated request enters here.
pub fn submitVerifiedWebHostOpen(self: *Server, mailbox: *VerifiedWebHostMailbox, document: []const u8) bool {
    if (!mailbox.reserveOpenEvent()) return false;
    const deliver = self.submit.verified_web_host_event orelse {
        mailbox.retire();
        return false;
    };
    if (mailbox.hooks == null or !self.running.load(.acquire) or self.managedListenerId() != mailbox.listener_id or
        VerifiedWebHostMailbox.clock(mailbox) >= mailbox.approval_deadline_ms or
        document.len == 0 or document.len > 128 or !VerifiedWebHostMailbox.live(mailbox))
    {
        mailbox.retire();
        return false;
    }
    var event: VerifiedWebHostOpen = .{ .mailbox = mailbox, .document_len = document.len };
    @memcpy(event.document[0..document.len], document);
    mailbox.retain();
    return deliver(self.submit.ctx, .{ .open = event });
}

pub const VerifiedWebHostOperation = union(enum) {
    redeem: Pairing.Ticket,
    publish: struct { sequence: u64, count: u64 },
    stop,
};

fn browserInteraction(request: rpc.Request) bool {
    return request == .web_debug and request.web_debug.action.interaction();
}

fn browserTimeout(pending: *const Pending) wire.Response {
    const request = pending.request;
    return .{ .failed = if (request == .domSummary)
        .{ .code = "DomTimeout", .message = "The DOM summary deadline elapsed" }
    else if (browserInteraction(request) and !pending.browser_interaction_approved.load(.acquire))
        .{ .code = "AttachApprovalTimeout", .message = "No approval or execution result was confirmed before the deadline. Do not retry this request." }
    else if (browserInteraction(request))
        .{ .code = "AttachExecutionTimeout", .message = "The deadline elapsed. The browser may have applied the interaction. Do not retry." }
    else if (request == .web_debug and request.web_debug.action.executionControl())
        .{ .code = "AttachTimeout", .message = "The deadline elapsed. The browser may have applied the execution-control action." }
    else
        .{ .code = "AttachTimeout", .message = "The browser operation deadline elapsed" } };
}

pub fn browserOperationFailed(pending: *const Pending) wire.Response {
    const request = pending.request;
    if (pending.browser_interaction_timed_out.load(.acquire)) return browserTimeout(pending);
    return .{ .failed = if (request == .domSummary)
        .{ .code = "DomUnavailable", .message = "The host could not read the authorized document" }
    else if (browserInteraction(request) and !pending.browser_interaction_approved.load(.acquire))
        .{ .code = "AttachApprovalUnavailable", .message = "No approval or execution result was confirmed. Do not retry this request." }
    else if (browserInteraction(request))
        .{ .code = "AttachExecutionUnconfirmed", .message = "The browser may have applied the interaction. No result was confirmed. Do not retry." }
    else if (request == .web_debug and request.web_debug.action.executionControl())
        .{ .code = "AttachUnavailable", .message = "No result was confirmed. The browser may have applied the execution-control action." }
    else
        .{ .code = "AttachUnavailable", .message = "The host could not complete the authorized browser operation" } };
}

/// Shared state for one browser document. No App code performs socket I/O.
/// The worker owns the raw FD and the App owns all task and seat decisions.
pub const DebugFlow = struct {
    pub const Phase = enum { approval, active, closed };
    const Operation = struct {
        id: u32,
        deadline_ms: u64,
        pending: *Pending,
        awaiting_approval: bool,
    };
    const View = struct {
        phase: Phase,
        deadline_ms: u64,
        id: ?u32,
    };
    pub const Kind = enum { dom, attach };
    pub const Reply = union(enum) {
        failed,
        dom: WebDom.Counts,
        attach: []const u8,

        pub fn deinit(self: Reply) void {
            if (self == .attach) std.heap.page_allocator.free(self.attach);
        }
    };
    pub const Completion = struct { pending: *Pending, reply: Reply };

    kind: DebugFlow.Kind,
    scope: ?WebAttach.Scope,

    listener_id: ListenerId,
    connection_id: ConnectionId,
    document: WebDom.Document,
    notify_main: ?*const fn () callconv(.c) void,
    provider: VerifiedWebHostMailbox.Hooks,
    mutex: std.Io.Mutex = .init,
    refs: std.atomic.Value(u8) = .init(1),
    phase: Phase = .approval,
    deadline_ms: u64,
    next_id: u32 = 0,
    op: ?Operation = null,
    result: ?Reply = null,

    pub fn retain(self: *DebugFlow) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *DebugFlow) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.op) |op| {
            op.pending.complete(VerifiedWebHostMailbox.gate_io.io(), browserOperationFailed(op.pending));
            op.pending.release();
        }
        if (self.result) |reply| reply.deinit();
        self.provider.release(self.provider.context);
        std.heap.page_allocator.destroy(self);
    }

    pub fn now() u64 {
        return VerifiedWebHostMailbox.clockMs();
    }

    fn expireLocked(self: *DebugFlow) void {
        const checked_at = now();
        if (checked_at >= self.deadline_ms or !self.provider.controlLive()) self.phase = .closed;
        if (self.op) |op| {
            if (checked_at >= op.deadline_ms and browserInteraction(op.pending.request))
                op.pending.browser_interaction_timed_out.store(true, .release);
            if (checked_at >= op.deadline_ms or op.pending.settled.load(.acquire) or
                !op.pending.webSessionStillLive()) self.phase = .closed;
        }
    }

    fn view(self: *DebugFlow) View {
        const gate_io = VerifiedWebHostMailbox.gate_io.io();
        self.mutex.lockUncancelable(gate_io);
        defer self.mutex.unlock(gate_io);
        self.expireLocked();
        const op = self.op;
        return .{
            .phase = self.phase,
            .deadline_ms = if (op) |pending| @min(self.deadline_ms, pending.deadline_ms) else self.deadline_ms,
            .id = if (op) |pending| pending.id else null,
        };
    }

    pub fn status(self: *DebugFlow) Phase {
        return self.view().phase;
    }

    pub fn approve(self: *DebugFlow) bool {
        const gate_io = VerifiedWebHostMailbox.gate_io.io();
        self.mutex.lockUncancelable(gate_io);
        defer self.mutex.unlock(gate_io);
        self.expireLocked();
        if (self.phase != .approval) return false;
        self.phase = .active;
        self.deadline_ms = now() +| WebDom.session_ms;
        return true;
    }

    pub fn start(self: *DebugFlow, pending: *Pending) bool {
        const gate_io = VerifiedWebHostMailbox.gate_io.io();
        self.mutex.lockUncancelable(gate_io);
        defer self.mutex.unlock(gate_io);
        self.expireLocked();
        const cutoff = pending.browser_deadline_ms orelse return false;
        const interaction = browserInteraction(pending.request);
        const deadline = @min(self.deadline_ms, if (interaction) cutoff -| WebDom.read_ms else cutoff);
        if (self.phase != .active or self.op != null or now() >= deadline or !self.allows(pending.request) or
            pending.settled.load(.acquire) or !pending.webSessionStillLive()) return false;
        self.next_id = std.math.add(u32, self.next_id, 1) catch {
            self.phase = .closed;
            return false;
        };
        pending.retain();
        self.op = .{ .id = self.next_id, .deadline_ms = deadline, .pending = pending, .awaiting_approval = interaction };
        return true;
    }

    pub fn allows(self: *const DebugFlow, request: rpc.Request) bool {
        return switch (self.kind) {
            .dom => request == .domSummary,
            .attach => request == .web_debug and (self.scope orelse return false).allows(request.web_debug.action),
        };
    }

    fn approveInteraction(self: *DebugFlow, approved: WebAttach.Approved) bool {
        const gate_io = VerifiedWebHostMailbox.gate_io.io();
        self.mutex.lockUncancelable(gate_io);
        defer self.mutex.unlock(gate_io);
        self.expireLocked();
        const op = if (self.op) |*current| current else return false;
        const checked_at = now();
        if (self.phase != .active or self.scope != .interact or !op.awaiting_approval or
            checked_at >= op.deadline_ms or self.result != null or op.id != approved.id or
            !std.mem.eql(u8, approved.document.slice(), self.document.slice())) return false;
        op.awaiting_approval = false;
        op.deadline_ms = @min(self.deadline_ms, checked_at +| WebDom.read_ms);
        op.pending.browser_execution_deadline_ms.store(op.deadline_ms, .release);
        op.pending.browser_interaction_approved.store(true, .release);
        return true;
    }

    pub fn cancel(self: *DebugFlow) void {
        const gate_io = VerifiedWebHostMailbox.gate_io.io();
        self.mutex.lockUncancelable(gate_io);
        defer self.mutex.unlock(gate_io);
        self.phase = .closed;
    }

    fn retainRequest(self: *DebugFlow, id: u32) ?*Pending {
        const gate_io = VerifiedWebHostMailbox.gate_io.io();
        self.mutex.lockUncancelable(gate_io);
        defer self.mutex.unlock(gate_io);
        self.expireLocked();
        const op = self.op orelse return null;
        if (self.phase != .active or op.id != id or self.result != null) return null;
        op.pending.retain();
        return op.pending;
    }

    // The caller transfers the reply only on success.
    fn publish(self: *DebugFlow, id: u32, reply: Reply) bool {
        const gate_io = VerifiedWebHostMailbox.gate_io.io();
        self.mutex.lockUncancelable(gate_io);
        defer self.mutex.unlock(gate_io);
        self.expireLocked();
        const op = self.op orelse return false;
        if (self.phase != .active or self.result != null or id != op.id or
            (op.awaiting_approval and reply != .failed)) return false;
        self.result = reply;
        return true;
    }

    /// Transfers the operation's private request reference to the App.
    pub fn takeCompletion(self: *DebugFlow) ?Completion {
        const gate_io = VerifiedWebHostMailbox.gate_io.io();
        self.mutex.lockUncancelable(gate_io);
        defer self.mutex.unlock(gate_io);
        self.expireLocked();
        const op = self.op orelse return null;
        if (self.phase != .closed and self.result == null) return null;
        defer self.op = null;
        defer self.result = null;
        if (self.phase == .closed) {
            if (self.result) |reply| reply.deinit();
            return .{ .pending = op.pending, .reply = .failed };
        }
        return .{ .pending = op.pending, .reply = self.result.? };
    }
};

pub const VerifiedWebHostEvent = union(enum) {
    open: VerifiedWebHostOpen,
    command: *VerifiedWebHostCommand,
    eof: struct { flow: *VerifiedWebHostMailbox, scope: Pairing.Scope },
    debug: *DebugFlow,

    pub fn mailbox(self: VerifiedWebHostEvent) ?*VerifiedWebHostMailbox {
        return switch (self) {
            .open => |open| open.mailbox,
            .command => |command| command.flow,
            .eof => |eof| eof.flow,
            .debug => null,
        };
    }

    pub fn reject(self: VerifiedWebHostEvent) void {
        switch (self) {
            .open => |open| open.reject(),
            .command => |command| {
                command.flow.retire();
                command.release();
            },
            .eof => |eof| eof.flow.release(),
            .debug => |flow| {
                flow.cancel();
                flow.release();
            },
        }
    }
};

/// One reference each for the connection worker and the App queue. The
/// ticket stays out of the queue's reusable inline storage.
pub const VerifiedWebHostCommand = struct {
    flow: *VerifiedWebHostMailbox,
    scope: Pairing.Scope,
    operation: VerifiedWebHostOperation,
    deadline_ms: u64,
    refs: std.atomic.Value(u8) = .init(2),
    done: std.Io.Event = .unset,
    accepted: bool = false,

    pub fn release(self: *VerifiedWebHostCommand) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.operation == .redeem) std.crypto.secureZero(u8, &self.operation.redeem);
        self.flow.release();
        std.heap.page_allocator.destroy(self);
    }

    /// Only the App consumer completes a posted command.
    pub fn complete(self: *VerifiedWebHostCommand, accepted: bool) void {
        self.accepted = accepted;
        self.done.set(VerifiedWebHostMailbox.gate_io.io());
    }

    pub fn live(self: *const VerifiedWebHostCommand) bool {
        const flow = self.flow;
        if (!VerifiedWebHostMailbox.live(flow)) return false;
        flow.mutex.lockUncancelable(VerifiedWebHostMailbox.gate_io.io());
        defer flow.mutex.unlock(VerifiedWebHostMailbox.gate_io.io());
        return flow.command_pending == self and VerifiedWebHostMailbox.clockMs() < self.deadline_ms;
    }

    pub fn prepareStopAck(self: *const VerifiedWebHostCommand) bool {
        if (self.operation != .stop) return false;
        const flow = self.flow;
        flow.mutex.lockUncancelable(VerifiedWebHostMailbox.gate_io.io());
        defer flow.mutex.unlock(VerifiedWebHostMailbox.gate_io.io());
        if (flow.phase != .delivered or !flow.app_owned or !flow.redeemed or flow.command_pending != self or
            !Pairing.sameScope(flow.scope.?, self.scope) or VerifiedWebHostMailbox.clockMs() >= self.deadline_ms)
            return false;
        flow.phase = .stop_ack;
        return true;
    }
};

/// The verified owner calls this on exit even when the queue is full or
/// shutting down. Invalidate the original stream before attempting delivery.
pub fn finishVerifiedWebHost(self: *Server, flow: *VerifiedWebHostMailbox) void {
    const scope = flow.finishScope() orelse return;
    if (!self.running.load(.acquire) or self.managedListenerId() != flow.listener_id) return;
    const deliver = self.submit.verified_web_host_event orelse return;
    flow.retain();
    _ = deliver(self.submit.ctx, .{ .eof = .{ .flow = flow, .scope = scope } });
}

/// Called by the sole reader/writer after decoding a bounded frame on the
/// verified stream. The scope comes from the mailbox, never from the frame.
pub fn postVerifiedWebHostCommand(
    self: *Server,
    flow: *VerifiedWebHostMailbox,
    operation: VerifiedWebHostOperation,
) ?*VerifiedWebHostCommand {
    const deliver = self.submit.verified_web_host_event orelse {
        self.finishVerifiedWebHost(flow);
        return null;
    };
    if (!self.running.load(.acquire) or self.managedListenerId() != flow.listener_id or
        flow.hooks == null or !VerifiedWebHostMailbox.live(flow))
    {
        self.finishVerifiedWebHost(flow);
        return null;
    }
    const command = flow.reserveCommand(operation) orelse {
        self.finishVerifiedWebHost(flow);
        return null;
    };
    if (!deliver(self.submit.ctx, .{ .command = command })) {
        command.release();
        self.finishVerifiedWebHost(flow);
        return null;
    }
    return command;
}

/// Wait only on the connection worker, then send the fixed ACK on that
/// same stream. False means the owner should close the connection.
pub fn serveVerifiedWebHostOperation(self: *Server, flow: *VerifiedWebHostMailbox, operation: VerifiedWebHostOperation) !bool {
    const command = self.postVerifiedWebHostCommand(flow, operation) orelse return false;
    defer command.release();
    errdefer self.finishVerifiedWebHost(flow);
    const accepted = try flow.sendCommandAck(command);
    if (!accepted or operation == .stop) {
        self.finishVerifiedWebHost(flow);
        return false;
    }
    return true;
}

const web_host_body_limit = 256;
const web_host_document_limit = 128;
const WebHostFrame = union(enum) {
    open: struct { bytes: [web_host_document_limit]u8 = undefined, len: usize },
    operation: VerifiedWebHostOperation,
};

fn webHostUnsigned(value: std.json.Value) !u64 {
    if (value != .number_string or value.number_string.len == 0) return error.InvalidWebHostFrame;
    for (value.number_string) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidWebHostFrame;
    }
    return std.fmt.parseInt(u64, value.number_string, 10) catch error.InvalidWebHostFrame;
}

fn parseWebHostFrame(body: []const u8) !WebHostFrame {
    if (body.len == 0 or body.len > web_host_body_limit or !std.unicode.utf8ValidateSlice(body))
        return error.InvalidWebHostFrame;

    // The short frame and any decoded JSON strings stay in bounded storage.
    // In particular, erase any decoded copies of the ticket.
    var scratch: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &scratch);
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const parsed = std.json.parseFromSlice(std.json.Value, fixed.allocator(), body, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    }) catch return error.InvalidWebHostFrame;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidWebHostFrame;
    const object = parsed.value.object;
    const method = object.get("method") orelse return error.InvalidWebHostFrame;
    if (method != .string) return error.InvalidWebHostFrame;
    if (std.mem.eql(u8, method.string, "web_host_open")) {
        if (object.count() != 2) return error.InvalidWebHostFrame;
        const document = object.get("document") orelse return error.InvalidWebHostFrame;
        if (document != .string or document.string.len == 0 or document.string.len > web_host_document_limit)
            return error.InvalidWebHostFrame;
        for (document.string) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidWebHostFrame;
        }
        var result: WebHostFrame = .{ .open = .{ .len = document.string.len } };
        @memcpy(result.open.bytes[0..document.string.len], document.string);
        return result;
    }
    if (std.mem.eql(u8, method.string, "web_host_redeem")) {
        if (object.count() != 2) return error.InvalidWebHostFrame;
        const hex = object.get("ticket") orelse return error.InvalidWebHostFrame;
        if (hex != .string or hex.string.len != 2 * @sizeOf(Pairing.Ticket)) return error.InvalidWebHostFrame;
        var ticket: Pairing.Ticket = undefined;
        defer std.crypto.secureZero(u8, &ticket);
        _ = std.fmt.hexToBytes(&ticket, hex.string) catch return error.InvalidWebHostFrame;
        return .{ .operation = .{ .redeem = ticket } };
    }
    if (std.mem.eql(u8, method.string, "web_host_publish")) {
        if (object.count() != 3) return error.InvalidWebHostFrame;
        const sequence = try webHostUnsigned(object.get("sequence") orelse return error.InvalidWebHostFrame);
        const count = try webHostUnsigned(object.get("count") orelse return error.InvalidWebHostFrame);
        if (sequence == 0) return error.InvalidWebHostFrame;
        return .{ .operation = .{ .publish = .{ .sequence = sequence, .count = count } } };
    }
    if (std.mem.eql(u8, method.string, "web_host_stop") and object.count() == 1)
        return .{ .operation = .stop };
    return error.InvalidWebHostFrame;
}

fn verifiedHostListenerCurrent(self: *Server, flow: *const VerifiedWebHostMailbox) bool {
    return self.running.load(.acquire) and self.managedListenerId() == flow.listener_id and
        (if (flow.hooks) |hooks| hooks.controlLive() else true);
}

fn HostReadBuffer(comptime limit: usize) type {
    return struct {
        bytes: [limit + 1]u8 = undefined,
        used: usize = 0,

        fn commit(self: *@This(), received: usize) !?[]const u8 {
            const end = self.used + received;
            if (std.mem.indexOfScalar(u8, self.bytes[self.used..end], '\n')) |offset| {
                const newline = self.used + offset;
                // The host waits for each reply before sending the next frame.
                // Reject pipelining rather than silently dropping a suffix.
                if (newline + 1 != end) return error.InvalidWebHostFrame;
                return self.bytes[0..newline];
            }
            self.used = end;
            if (end == self.bytes.len) return error.InvalidWebHostFrame;
            return null;
        }
    };
}

fn readVerifiedHostFrame(self: *Server, flow: *VerifiedWebHostMailbox, deadline_ms: ?u64) !?WebHostFrame {
    var buffer: HostReadBuffer(web_host_body_limit) = .{};
    defer std.crypto.secureZero(u8, &buffer.bytes);
    var frame_deadline = deadline_ms;
    while (self.verifiedHostListenerCurrent(flow) and flow.mayRead()) {
        const now = VerifiedWebHostMailbox.clockMs();
        const wait_ms: c_int = if (frame_deadline) |deadline| wait: {
            if (now >= deadline) return error.WebHostReadTimeout;
            break :wait @intCast(@min(deadline - now, 25));
        } else 25;
        var fds: [1]std.c.pollfd = .{.{ .fd = flow.fd, .events = std.c.POLL.IN, .revents = 0 }};
        const polled = std.c.poll(&fds, 1, wait_ms);
        if (polled < 0) {
            if (std.c.errno(polled) == .INTR) continue;
            return error.WebHostReadFailed;
        }
        if (polled == 0) continue;
        if (frame_deadline) |deadline| {
            if (VerifiedWebHostMailbox.clockMs() >= deadline) return error.WebHostReadTimeout;
        }
        if (fds[0].revents & (std.c.POLL.ERR | std.c.POLL.NVAL) != 0) return error.WebHostReadFailed;
        if (fds[0].revents & (std.c.POLL.IN | std.c.POLL.HUP) == 0) continue;
        const space = buffer.bytes[buffer.used..];
        const received = std.c.recv(flow.fd, space.ptr, space.len, std.c.MSG.DONTWAIT);
        if (received < 0) {
            switch (std.c.errno(received)) {
                .AGAIN, .INTR => continue,
                else => return error.WebHostReadFailed,
            }
        }
        if (received == 0) return if (buffer.used == 0) null else error.TruncatedWebHostFrame;
        if (try buffer.commit(@intCast(received))) |body| {
            if (!flow.probePeer(true)) return error.InvalidWebHostFrame;
            return try parseWebHostFrame(body);
        }
        // Idle active flows are governed by the existing App lease. Once
        // an active frame starts, give that one frame a fixed read budget.
        if (frame_deadline == null) frame_deadline = VerifiedWebHostMailbox.clockMs() +| 1_000;
    }
    return null;
}

/// Entry for the future mutually authenticated connection worker, outside
/// the regular handshake. The caller supplies the untouched, exclusively
/// owned stream's mailbox, keeps its owner reference, and closes the
/// original FD when this returns. Never return this flow to ordinary MCP.
pub fn serveVerifiedWebHost(self: *Server, flow: *VerifiedWebHostMailbox) !void {
    if (comptime !bounded_web_write) return error.UnsupportedWebHostTransport;
    defer self.finishVerifiedWebHost(flow);
    if (flow.hooks == null or self.submit.verified_web_host_event == null or !self.verifiedHostListenerCurrent(flow))
        return error.InvalidWebHostAdmission;

    // Darwin AF_UNIX may ignore MSG_DONTWAIT. The FD is dedicated and
    // remains nonblocking for the rest of this worker's ownership.
    _ = try enterWebWriteMode(flow.fd);
    {
        var opening = (try self.readVerifiedHostFrame(flow, flow.approval_deadline_ms)) orelse return;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&opening));
        if (opening != .open) return error.InvalidWebHostFrame;
        if (!self.submitVerifiedWebHostOpen(flow, opening.open.bytes[0..opening.open.len])) return;
        try flow.sendOpenReply();
    }
    {
        var redeeming = (try self.readVerifiedHostFrame(flow, flow.approval_deadline_ms)) orelse return;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&redeeming));
        if (redeeming != .operation or redeeming.operation != .redeem) return error.InvalidWebHostFrame;
        if (!try self.serveVerifiedWebHostOperation(flow, redeeming.operation)) return;
    }

    try self.serveVerifiedWebHostActive(flow);
}

fn serveVerifiedWebHostActive(self: *Server, flow: *VerifiedWebHostMailbox) !void {
    // App's original lease timer revokes and shuts down this physical flow,
    // including while the reader is idle. No activity extends that lease.
    while (true) {
        var frame = (try self.readVerifiedHostFrame(flow, null)) orelse return;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&frame));
        if (frame != .operation or frame.operation == .redeem) return error.InvalidWebHostFrame;
        if (!try self.serveVerifiedWebHostOperation(flow, frame.operation)) return;
    }
}

fn pollDebugFrame(fd: c_int, buffer: anytype, wait_ms: c_int) !?[]const u8 {
    var fds: [1]std.c.pollfd = .{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
    const polled = std.c.poll(&fds, 1, wait_ms);
    if (polled < 0 and std.c.errno(polled) == .INTR) return null;
    if (polled < 0 or fds[0].revents & (std.c.POLL.ERR | std.c.POLL.NVAL | std.c.POLL.HUP) != 0)
        return error.DebugDisconnected;
    if (polled == 0 or fds[0].revents & std.c.POLL.IN == 0) return null;
    const space = buffer.bytes[buffer.used..];
    const received = std.c.recv(fd, space.ptr, space.len, std.c.MSG.DONTWAIT);
    if (received < 0) switch (std.c.errno(received)) {
        .INTR, .AGAIN => return null,
        else => return error.DebugDisconnected,
    };
    if (received == 0) return error.DebugDisconnected;
    const body = (try buffer.commit(@intCast(received))) orelse return null;
    buffer.used = 0;
    return body;
}

fn postDebugEvent(self: *Server, flow: *DebugFlow) bool {
    const deliver = self.submit.verified_web_host_event orelse return false;
    flow.retain();
    return deliver(self.submit.ctx, .{ .debug = flow });
}

const DebugSend = struct {
    io: std.Io,
    fd: c_int,
    flow: ?*DebugFlow,
    id: ?u32,
    cancelled: ?*const std.atomic.Value(bool) = null,

    fn sendOnce(self: DebugSend, deadline: std.Io.Clock.Timestamp, bytes: []const u8) WebWriteError!WebSendResult {
        if (self.cancelled) |flag| {
            if (flag.load(.acquire)) return error.WebWriteCancelled;
        }
        if (deadline.durationFromNow(self.io).raw.nanoseconds <= 0) return error.WebWriteTimeout;
        const flow = self.flow orelse return sendWebNonblocking(self.fd, bytes);
        const gate_io = VerifiedWebHostMailbox.gate_io.io();
        flow.mutex.lockUncancelable(gate_io);
        defer flow.mutex.unlock(gate_io);
        flow.expireLocked();
        if (flow.phase != .active) return error.WebWriteCancelled;
        if (deadline.durationFromNow(self.io).raw.nanoseconds <= 0) return error.WebWriteTimeout;
        if (self.cancelled) |flag| {
            if (flag.load(.acquire)) return error.WebWriteCancelled;
        }
        if (self.id) |expected| {
            const op = flow.op orelse return error.WebWriteCancelled;
            if (op.id != expected or flow.result != null) return error.WebWriteCancelled;
        }
        return sendWebNonblocking(self.fd, bytes);
    }
};

fn sendDebugFrame(self: *Server, fd: c_int, deadline_ms: u64, frame: []const u8, flow: ?*DebugFlow, id: ?u32) !void {
    // Never poll or wait in the revocation gate. Only the nonblocking send
    // races cancel there, and waits use the original absolute deadline.
    const deadline = VerifiedWebHostMailbox.absoluteDeadline(@min(deadline_ms, DebugFlow.now() +| 25));
    try writeWebBytesUsing(self.io, fd, deadline, frame, false, DebugSend{
        .io = self.io,
        .fd = fd,
        .flow = flow,
        .id = id,
    });
}

const DebugProtocol = struct {
    ready: []const u8,
    deny: []const u8,
    stop: []const u8,
    cancel: []const u8,
};

const dom_protocol: DebugProtocol = .{
    .ready = "{\"type\":\"debug_ready\",\"ok\":true}\n",
    .deny = "{\"type\":\"debug_ready\",\"ok\":false}\n",
    .stop = "{\"type\":\"debug_stop\"}\n",
    .cancel = "debug_cancel",
};
const attach_protocol: DebugProtocol = .{
    .ready = "{\"type\":\"attach_ready\",\"ok\":true}\n",
    .deny = "{\"type\":\"attach_ready\",\"ok\":false}\n",
    .stop = "{\"type\":\"attach_stop\"}\n",
    .cancel = "attach_cancel",
};

fn formatDebugControl(bytes: []u8, kind: []const u8, id: u32, document: []const u8) ![]const u8 {
    return std.fmt.bufPrint(bytes, "{{\"type\":\"{s}\",\"id\":{d},\"document\":\"{s}\"}}\n", .{
        kind, id, document,
    });
}

fn formatAttachRun(bytes: []u8, id: u32, document: []const u8, request: WebAttach.Request) ![]const u8 {
    var out: std.Io.Writer = .fixed(bytes);
    try std.json.Stringify.value(.{
        .type = "attach_run",
        .id = id,
        .document = document,
        .action = @tagName(request.action),
        .args = std.json.Value{ .object = request.args },
    }, .{}, &out);
    try out.writeByte('\n');
    return out.buffered();
}

const DebugFrame = union(enum) {
    open: struct { document: WebDom.Document, scope: ?WebAttach.Scope },
    stop,
    approved: WebAttach.Approved,
    dom: WebDom.Result,
    attach: WebAttach.Result,
};

fn parseDebugFrame(comptime kind: DebugFlow.Kind, alloc: Allocator, body: []const u8) !DebugFrame {
    if (kind == .dom) {
        return switch (try WebDom.parse(body)) {
            .debug_open => |document| .{ .open = .{ .document = document, .scope = null } },
            .debug_stop => .stop,
            .dom_result => |result| .{ .dom = result },
        };
    }
    return switch (try WebAttach.parse(alloc, body)) {
        .attach_open => |open| .{ .open = .{ .document = open.document, .scope = open.scope } },
        .attach_stop => .stop,
        .attach_approved => |approved| .{ .approved = approved },
        .attach_result => |result| .{ .attach = result },
    };
}

const SentDebugOperation = struct {
    id: u32,
    pending: *Pending,
};

fn serveVerifiedDebug(self: *Server, comptime kind: DebugFlow.Kind, proof: VerifiedWebHostProof) !void {
    const protocol = if (kind == .dom) dom_protocol else attach_protocol;
    const fd = proof.fd;
    const started = DebugFlow.now();
    if (proof.approval_deadline_ms <= started or proof.approval_deadline_ms - started > WebDom.approval_ms)
        return error.InvalidWebHostAdmission;
    _ = try enterWebWriteMode(fd);
    var buffer: HostReadBuffer(if (kind == .dom) WebDom.frame_limit else WebAttach.result_limit) = .{};
    const opening_frame = opening: {
        while (self.managedListenerId() == proof.listener_id and DebugFlow.now() < proof.approval_deadline_ms) {
            const body = (try pollDebugFrame(fd, &buffer, 20)) orelse continue;
            var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer arena.deinit();
            const message = try parseDebugFrame(kind, arena.allocator(), body);
            if (message != .open or DebugFlow.now() >= proof.approval_deadline_ms) return error.InvalidDebugFrame;
            break :opening message.open;
        }
        return;
    };

    const connection = nextWebIdentity(ConnectionId) orelse return error.ConnectionIdExhausted;
    const flow = try std.heap.page_allocator.create(DebugFlow);
    proof.hooks.retain(proof.hooks.context);
    flow.* = .{
        .kind = kind,
        .listener_id = proof.listener_id,
        .connection_id = connection,
        .document = opening_frame.document,
        .scope = opening_frame.scope,
        .notify_main = proof.hooks.notify_main,
        .provider = proof.hooks,
        .deadline_ms = proof.approval_deadline_ms,
    };
    defer flow.release();
    var handles: WebAttach.Handles = .{};
    defer handles.deinit();
    var ready = false;
    var sent: ?SentDebugOperation = null;
    var last_sent: u32 = 0;
    var peer_stopped = false;
    defer {
        flow.cancel();
        _ = self.postDebugEvent(flow);
        if (!peer_stopped and self.managedListenerId() == proof.listener_id) {
            if (sent) |operation| {
                var bytes: [WebDom.frame_limit + 1]u8 = undefined;
                if (formatDebugControl(&bytes, protocol.cancel, operation.id, flow.document.slice())) |frame| {
                    self.sendDebugFrame(fd, DebugFlow.now() +| 25, frame, null, null) catch {};
                } else |_| {}
            } else if (ready) {
                self.sendDebugFrame(fd, DebugFlow.now() +| 25, protocol.stop, null, null) catch {};
            } else {
                self.sendDebugFrame(fd, proof.approval_deadline_ms, protocol.deny, null, null) catch {};
            }
        }
        if (sent) |operation| operation.pending.release();
    }
    if (!self.postDebugEvent(flow)) return;

    while (self.managedListenerId() == proof.listener_id) {
        const current = flow.view();
        if (current.phase == .closed) return;
        if (current.phase == .active) {
            if (!ready) {
                try self.sendDebugFrame(fd, proof.approval_deadline_ms, protocol.ready, flow, null);
                ready = true;
            }
            if (current.id) |id| {
                if (id > last_sent) {
                    const pending = flow.retainRequest(id) orelse return;
                    var transferred = false;
                    defer if (!transferred) pending.release();
                    last_sent = id;
                    var command: [if (kind == .dom) WebDom.frame_limit + 1 else WebAttach.command_limit + 1]u8 = undefined;
                    const frame: ?[]const u8 = if (kind == .dom)
                        try formatDebugControl(&command, "dom_read", id, flow.document.slice())
                    else if (handles.allows(pending.request.web_debug))
                        formatAttachRun(&command, id, flow.document.slice(), pending.request.web_debug) catch null
                    else
                        null;
                    if (frame) |bytes| {
                        sent = .{ .id = id, .pending = pending };
                        transferred = true;
                        try self.sendDebugFrame(fd, current.deadline_ms, bytes, flow, id);
                    } else {
                        if (!flow.publish(id, .failed) or !self.postDebugEvent(flow)) return;
                    }
                }
            }
        }
        const left = current.deadline_ms -| DebugFlow.now();
        if (left == 0) return;
        const body = (try pollDebugFrame(fd, &buffer, @intCast(@min(left, 20)))) orelse continue;
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const message = try parseDebugFrame(kind, arena.allocator(), body);
        if (message == .stop) {
            peer_stopped = true;
            return;
        }
        const operation = sent orelse return error.InvalidDebugFrame;
        if (message == .approved) {
            if (operation.id != message.approved.id or !flow.approveInteraction(message.approved))
                return error.InvalidDebugFrame;
            continue;
        }
        var reply: DebugFlow.Reply = .failed;
        var published = false;
        defer if (!published) reply.deinit();
        switch (message) {
            .open, .stop, .approved => return error.InvalidDebugFrame,
            .dom => |result| {
                if (result.id != operation.id or !std.mem.eql(u8, result.document.slice(), flow.document.slice()))
                    return error.InvalidDebugFrame;
                if (result.counts) |counts| reply = .{ .dom = counts };
            },
            .attach => |result| {
                if (result.id != operation.id or !std.mem.eql(u8, result.document.slice(), flow.document.slice()))
                    return error.InvalidDebugFrame;
                if (result.value) |value| {
                    const request = operation.pending.request.web_debug;
                    if (!WebAttach.validResult(request, value)) return error.InvalidDebugFrame;
                    try handles.observe(request, value);
                    const json = try std.json.Stringify.valueAlloc(std.heap.page_allocator, value, .{});
                    reply = .{ .attach = json };
                    if (json.len > WebAttach.result_limit) return error.InvalidDebugFrame;
                }
            },
        }
        if (!flow.publish(operation.id, reply)) return error.InvalidDebugFrame;
        published = true;
        sent = null;
        operation.pending.release();
        if (!self.postDebugEvent(flow)) return;
    }
}

/// One delayed open reply on a dedicated, mutually authenticated AF_UNIX
/// stream. Only the accepted-stream owner can construct this, after the
/// trusted bootstrap has selected the listener and verified this exact FD.
/// Ordinary MCP never constructs it. It does not borrow Server or a slot.
pub const VerifiedWebHostMailbox = struct {
    const Self = @This();
    const gate_io = std.Io.Threaded.global_single_threaded;
    const Phase = enum { awaiting_claim, claimed, queued, sending, delivered, stop_ack, retired };
    const Queued = struct { scope: Pairing.Scope, ticket: Pairing.Ticket, deadline_ms: u64 };
    const PeekResult = enum { clear, interrupted };
    const TestReplyIo = struct {
        ctx: *anyopaque,
        now: *const fn (*anyopaque) std.Io.Timestamp,
        peek: *const fn (*anyopaque) PeekResult,
    };

    /// Independent trusted session state, held until the mailbox's final
    /// release. Its lookup must not borrow a Server, slot or App. The host
    /// tick callback is process-lifetime code with no instance userdata.
    /// Every stream for the same App uses the same callback. App copies
    /// only that code pointer into its coalesced notification.
    pub const Hooks = struct {
        context: *anyopaque,
        retain: *const fn (*anyopaque) void,
        release: *const fn (*anyopaque) void,
        // Null uses the App's own verified CLI records and normal main
        // queue wake, without lending App state to the transport provider.
        session_epoch: ?*const fn (*anyopaque, ListenerId, Bus.Id, []const u8) ?SessionEpoch = null,
        notify_main: ?*const fn () callconv(.c) void = null,
        control_live: ?*const fn (*anyopaque) bool = null,

        fn controlLive(self: Hooks) bool {
            const check = self.control_live orelse return true;
            return check(self.context);
        }
    };

    listener_id: ListenerId,
    connection_id: ConnectionId,
    approval_deadline_ms: u64,
    fd: c_int,
    hooks: ?Hooks,
    open_posted: bool = false,
    eof_posted: bool = false,
    command_pending: ?*const VerifiedWebHostCommand = null,
    redeemed: bool = false,
    refs: std.atomic.Value(u8) = .init(1),
    mutex: std.Io.Mutex = .init,
    ready: std.Io.Event = .unset,
    phase: Phase = .awaiting_claim,
    scope: ?Pairing.Scope = null,
    app_owned: bool = false,
    document: [128]u8 = @splat(0),
    document_len: usize = 0,
    reply: Queued = undefined,
    test_reply_io: if (builtin.is_test) ?TestReplyIo else void =
        if (builtin.is_test) null else {},

    /// The caller keeps its original FD and the initial mailbox reference.
    /// admission_deadline_ms uses the same .awake clock as clock().
    pub fn createVerified(listener_id: ListenerId, stream_fd: c_int, admission_deadline_ms: u64, hooks: ?Hooks) !*Self {
        if (comptime !bounded_web_write) return error.UnsupportedWebHostTransport;
        const now = clockMs();
        if (@intFromEnum(listener_id) == 0 or admission_deadline_ms <= now or admission_deadline_ms - now > 30_000)
            return error.InvalidWebHostAdmission;
        const connection_id = nextWebIdentity(ConnectionId) orelse return error.ConnectionIdExhausted;
        const fd = std.c.fcntl(stream_fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
        if (fd < 0) return error.WebWriteFailed;
        errdefer _ = std.c.close(fd);
        const self = try std.heap.page_allocator.create(Self);
        self.* = .{
            .listener_id = listener_id,
            .connection_id = connection_id,
            .approval_deadline_ms = admission_deadline_ms,
            .fd = fd,
            .hooks = hooks,
        };
        if (hooks) |provider| provider.retain(provider.context);
        return self;
    }

    fn clockMs() u64 {
        const now: std.Io.Timestamp = .now(gate_io.io(), .awake);
        return @intCast(@max(now.toMilliseconds(), 0));
    }

    pub fn clock(_: *anyopaque) u64 {
        return clockMs();
    }

    fn fromContext(ctx: *anyopaque) *Self {
        return @ptrCast(@alignCast(ctx));
    }

    /// Take one reference before posting the internal App event. The event
    /// drops it after open returns, whether or not claim took its own ref.
    pub fn retain(self: *Self) void {
        _ = self.refs.fetchAdd(1, .acq_rel);
    }

    pub fn release(self: *Self) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (comptime bounded_web_write) _ = std.c.close(self.fd);
        if (self.hooks) |provider| provider.release(provider.context);
        std.heap.page_allocator.destroy(self);
    }

    fn reserveOpenEvent(self: *Self) bool {
        self.mutex.lockUncancelable(gate_io.io());
        defer self.mutex.unlock(gate_io.io());
        if (self.phase != .awaiting_claim or self.open_posted) return false;
        self.open_posted = true;
        return true;
    }

    pub fn sessionEpoch(ctx: *anyopaque, terminal_id: Bus.Id, session: []const u8) ?SessionEpoch {
        const self = fromContext(ctx);
        const provider = self.hooks orelse return null;
        const lookup = provider.session_epoch orelse return null;
        return lookup(provider.context, self.listener_id, terminal_id, session);
    }

    fn mayRead(self: *Self) bool {
        self.mutex.lockUncancelable(gate_io.io());
        defer self.mutex.unlock(gate_io.io());
        return self.phase == .awaiting_claim or (self.phase == .delivered and self.app_owned and self.command_pending == null);
    }

    /// While waiting for App, do not consume next-frame bytes. Read
    /// readiness or EOF must end this reply round instead.
    fn checkWaitingPeer(self: *const Self) WebWriteError!void {
        var fds: [1]std.c.pollfd = .{.{ .fd = self.fd, .events = std.c.POLL.IN, .revents = 0 }};
        const result = std.c.poll(&fds, 1, 0);
        if (result < 0) {
            if (std.c.errno(result) == .INTR) return;
            return error.WebWriteFailed;
        }
        if (fds[0].revents & (std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL) != 0)
            return error.WebWriteCancelled;
        if (fds[0].revents & std.c.POLL.IN != 0) return error.WebHostEarlyInput;
    }

    /// The writer has already established nonblocking mode. Probe in the
    /// send gate immediately before each syscall, without consuming input.
    /// The boundary is submission of the final reply bytes to the kernel.
    /// This cannot establish when the other endpoint reads those bytes.
    fn checkBeforeSend(self: *const Self) WebWriteError!PeekResult {
        var byte: [1]u8 = undefined;
        const received = std.c.recv(self.fd, &byte, byte.len, std.c.MSG.PEEK | std.c.MSG.DONTWAIT);
        if (received > 0) return error.WebHostEarlyInput;
        if (received == 0) return error.WebWriteCancelled;
        return switch (std.c.errno(received)) {
            .AGAIN => .clear,
            .INTR => .interrupted,
            else => error.WebWriteFailed,
        };
    }

    fn sendDeadlineReached(self: *const Self, cutoff: std.Io.Timestamp) bool {
        const now: std.Io.Timestamp = current: {
            if (comptime builtin.is_test) {
                if (self.test_reply_io) |fixture| break :current fixture.now(fixture.ctx);
            }
            break :current .now(gate_io.io(), .awake);
        };
        return now.nanoseconds >= cutoff.nanoseconds;
    }

    /// Caller holds the original flow gate and has enabled nonblocking
    /// mode. An interrupted peek may retry only before the original cutoff.
    fn sendCheckedReply(self: *const Self, cutoff: std.Io.Timestamp, bytes: []const u8) WebWriteError!WebSendResult {
        if (self.hooks) |provider| {
            if (!provider.controlLive()) return error.WebWriteCancelled;
        }
        if (self.sendDeadlineReached(cutoff)) return error.WebWriteTimeout;
        const peek_result = peek: {
            if (comptime builtin.is_test) {
                if (self.test_reply_io) |fixture| break :peek fixture.peek(fixture.ctx);
            }
            break :peek try self.checkBeforeSend();
        };
        if (peek_result == .interrupted) return .interrupted;
        if (self.sendDeadlineReached(cutoff)) return error.WebWriteTimeout;
        return sendWebNonblocking(self.fd, bytes);
    }

    fn probePeer(self: *const Self, before_reply: bool) bool {
        if (comptime !bounded_web_write) return false;
        if (self.hooks) |provider| {
            if (!provider.controlLive()) return false;
        }
        // Before the open reply there is no valid pipelined input. Reject
        // read readiness too, so a peer half-close cannot queue a ticket.
        const readable: c_short = if (before_reply) std.c.POLL.IN else 0;
        var fds: [1]std.c.pollfd = .{.{ .fd = self.fd, .events = readable, .revents = 0 }};
        const result = std.c.poll(&fds, 1, 0);
        const invalid = readable | std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL;
        return result >= 0 and fds[0].revents & invalid == 0;
    }

    pub fn live(ctx: *anyopaque) bool {
        const self = fromContext(ctx);
        const phase = snapshot: {
            self.mutex.lockUncancelable(gate_io.io());
            defer self.mutex.unlock(gate_io.io());
            break :snapshot self.phase;
        };
        return phase != .retired and self.probePeer(phase == .awaiting_claim or phase == .claimed or phase == .queued);
    }

    pub fn claim(ctx: *anyopaque, scope: Pairing.Scope, document: []const u8, deadline_ms: u64) bool {
        const self = fromContext(ctx);
        if (!self.probePeer(true)) return false;
        self.mutex.lockUncancelable(gate_io.io());
        defer self.mutex.unlock(gate_io.io());
        if (self.phase != .awaiting_claim or scope.host.instance != @intFromEnum(self.listener_id) or
            scope.host.connection != @intFromEnum(self.connection_id) or deadline_ms != self.approval_deadline_ms or
            document.len == 0 or document.len > self.document.len or clockMs() >= deadline_ms)
            return false;

        @memcpy(self.document[0..document.len], document);
        self.document_len = document.len;
        self.scope = scope;
        self.phase = .claimed;
        self.retain();
        self.app_owned = true;
        return true;
    }

    pub fn enqueue(ctx: *anyopaque, scope: Pairing.Scope, ticket: Pairing.Ticket, send_before_ms: u64) bool {
        const self = fromContext(ctx);
        if (!self.probePeer(true)) return false;
        self.mutex.lockUncancelable(gate_io.io());
        defer self.mutex.unlock(gate_io.io());
        if (self.phase != .claimed or !Pairing.sameScope(self.scope.?, scope) or
            send_before_ms > self.approval_deadline_ms or clockMs() >= send_before_ms)
            return false;

        self.reply = .{ .scope = scope, .ticket = ticket, .deadline_ms = send_before_ms };
        self.phase = .queued;
        self.ready.set(gate_io.io());
        return true;
    }

    fn retireLocked(self: *Self) void {
        if (self.phase == .retired) return;
        if (self.phase == .queued) std.crypto.secureZero(u8, &self.reply.ticket);
        std.crypto.secureZero(u8, &self.document);
        self.document_len = 0;
        self.phase = .retired;
        self.command_pending = null;
        self.ready.set(gate_io.io());
    }

    /// Connection owner calls this on EOF, navigation, listener teardown or
    /// any exit before releasing its reference. shutdown wakes in-flight I/O.
    pub fn retire(self: *Self) void {
        self.mutex.lockUncancelable(gate_io.io());
        self.retireLocked();
        self.mutex.unlock(gate_io.io());
        stopWebSocket(self.fd);
    }

    fn revokeSendLocked(self: *Self, scope: Pairing.Scope) bool {
        if (!self.app_owned or !Pairing.sameScope(self.scope.?, scope)) return false;
        // A prepared stop already excludes ordinary sends. The terminal
        // ACK still needs App to drop ownership and publish completion.
        if (self.phase != .stop_ack) self.retireLocked();
        return true;
    }

    /// App calls this before clearing its authorization. The claim
    /// reference stays valid until the later cancel, even after retirement.
    pub fn revokeSend(ctx: *anyopaque, scope: Pairing.Scope) void {
        const self = fromContext(ctx);
        self.mutex.lockUncancelable(gate_io.io());
        defer self.mutex.unlock(gate_io.io());
        _ = self.revokeSendLocked(scope);
    }

    pub fn cancel(ctx: *anyopaque, scope: Pairing.Scope) void {
        const self = fromContext(ctx);
        self.mutex.lockUncancelable(gate_io.io());
        if (!self.revokeSendLocked(scope)) {
            self.mutex.unlock(gate_io.io());
            return;
        }
        self.app_owned = false;
        const stop_ack = self.phase == .stop_ack;
        self.mutex.unlock(gate_io.io());
        // The App reference pins the duplicate until shutdown is complete.
        if (!stop_ack) stopWebSocket(self.fd);
        self.release();
    }

    fn finishScope(self: *Self) ?Pairing.Scope {
        self.mutex.lockUncancelable(gate_io.io());
        const scope = if (self.eof_posted) null else self.scope;
        self.eof_posted = true;
        self.retireLocked();
        self.mutex.unlock(gate_io.io());
        stopWebSocket(self.fd);
        return scope;
    }

    fn reserveCommand(self: *Self, operation: VerifiedWebHostOperation) ?*VerifiedWebHostCommand {
        const command = std.heap.page_allocator.create(VerifiedWebHostCommand) catch return null;
        self.mutex.lockUncancelable(gate_io.io());
        defer self.mutex.unlock(gate_io.io());
        const now = clockMs();
        const command_budget_ms = 1_000;
        const limit = switch (operation) {
            .redeem => @min(self.approval_deadline_ms, now +| command_budget_ms),
            .publish, .stop => now +| command_budget_ms,
        };
        if (self.phase != .delivered or !self.app_owned or self.command_pending != null or now >= limit or
            ((operation == .redeem) == self.redeemed))
        {
            std.heap.page_allocator.destroy(command);
            return null;
        }
        self.command_pending = command;
        self.retain();
        command.* = .{ .flow = self, .scope = self.scope.?, .operation = operation, .deadline_ms = limit };
        return command;
    }

    const AckSender = struct {
        command: *const VerifiedWebHostCommand,

        fn sendOnce(self: @This(), deadline: std.Io.Clock.Timestamp, bytes: []const u8) WebWriteError!WebSendResult {
            const flow = self.command.flow;
            const io = gate_io.io();
            flow.mutex.lockUncancelable(io);
            defer flow.mutex.unlock(io);
            const current = flow.command_pending == self.command and self.command.done.isSet() and
                ((flow.phase == .delivered and flow.app_owned) or
                    (flow.phase == .stop_ack and !flow.app_owned and
                        self.command.operation == .stop and self.command.accepted));
            if (!current or !Pairing.sameScope(flow.scope.?, self.command.scope)) return error.WebWriteCancelled;
            return flow.sendCheckedReply(deadline.raw, bytes);
        }
    };

    /// The original connection worker owns the command reference and is
    /// the only writer. The App can finish or retire it while we wait.
    pub fn sendCommandAck(self: *Self, command: *VerifiedWebHostCommand) !bool {
        if (command.flow != self) return error.WebWriteCancelled;
        errdefer self.retire();
        const io = gate_io.io();
        const cutoff = absoluteDeadline(command.deadline_ms);
        while (true) {
            try self.checkWaitingPeer();
            if (!live(self)) return error.WebWriteCancelled;
            const remaining = cutoff.durationFromNow(io).raw.nanoseconds;
            if (remaining <= 0) return error.WebWriteTimeout;
            command.done.waitTimeout(io, .{ .duration = .{
                .raw = .fromNanoseconds(@min(remaining, 25 * std.time.ns_per_ms)),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return error.WebWriteCancelled,
            };
            break;
        }
        const budget: std.Io.Clock.Timestamp = .fromNow(io, .{
            .clock = .awake,
            .raw = .fromMilliseconds(web_write_budget_ms),
        });
        const deadline = if (cutoff.raw.nanoseconds < budget.raw.nanoseconds) cutoff else budget;
        const ack = if (command.accepted) "{\"ok\":true}\n" else "{\"ok\":false}\n";
        try writeWebBytesUsing(io, self.fd, deadline, ack, true, AckSender{ .command = command });
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.command_pending != command) return error.WebWriteCancelled;
        self.command_pending = null;
        if (command.accepted and command.operation == .redeem) self.redeemed = true;
        return command.accepted;
    }

    fn takeForSendLocked(self: *Self, now_ms: u64, peer_live: bool) ?Queued {
        if (self.phase != .queued) return null;
        if (now_ms >= self.reply.deadline_ms or !peer_live) {
            self.retireLocked();
            return null;
        }
        const reply = self.reply;
        std.crypto.secureZero(u8, &self.reply.ticket);
        self.phase = .sending;
        return reply;
    }

    fn readyReply(self: *Self) ?Queued {
        const peer_live = self.probePeer(true);
        self.mutex.lockUncancelable(gate_io.io());
        defer self.mutex.unlock(gate_io.io());
        return self.takeForSendLocked(clockMs(), peer_live);
    }

    const ReplySender = struct {
        mailbox: *Self,
        scope: Pairing.Scope,

        // The writer establishes nonblocking mode before starting the loop.
        // Keep the actual send in the same gate as cancel/retire. No poll,
        // retry or wait is performed while the gate is held.
        fn sendOnce(self: @This(), deadline: std.Io.Clock.Timestamp, bytes: []const u8) WebWriteError!WebSendResult {
            const mailbox = self.mailbox;
            const io = gate_io.io();
            mailbox.mutex.lockUncancelable(io);
            defer mailbox.mutex.unlock(io);
            if (mailbox.phase != .sending or !mailbox.app_owned or
                !Pairing.sameScope(mailbox.scope.?, self.scope)) return error.WebWriteCancelled;
            const cutoff = Self.absoluteDeadline(mailbox.reply.deadline_ms);
            return mailbox.sendCheckedReply(.{
                .nanoseconds = @min(deadline.raw.nanoseconds, cutoff.raw.nanoseconds),
            }, bytes);
        }
    };

    /// Run only on the sole connection reader/writer, after open was
    /// dispatched. No ordinary buffered reads/writes may share this FD
    /// while the bounded writer temporarily adjusts Darwin socket flags.
    /// The connection owner must also retire this mailbox on EOF/navigation.
    pub fn sendOpenReply(self: *Self) !void {
        const io = gate_io.io();
        const approval = absoluteDeadline(self.approval_deadline_ms);
        errdefer self.retire();
        while (true) {
            try self.checkWaitingPeer();
            if (!live(self)) return error.WebWriteCancelled;
            const remaining = approval.durationFromNow(io).raw.nanoseconds;
            if (remaining <= 0) return error.WebWriteTimeout;
            self.ready.waitTimeout(io, .{ .duration = .{
                .raw = .fromNanoseconds(@min(remaining, 25 * std.time.ns_per_ms)),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return error.WebWriteCancelled,
            };
            break;
        }

        var reply = self.readyReply() orelse return error.WebWriteCancelled;
        defer std.crypto.secureZero(u8, &reply.ticket);
        var hex = std.fmt.bytesToHex(reply.ticket, .lower);
        defer std.crypto.secureZero(u8, &hex);
        var frame: [96]u8 = undefined;
        defer std.crypto.secureZero(u8, &frame);
        const bytes = std.fmt.bufPrint(&frame, "{{\"ok\":true,\"ticket\":\"{s}\"}}\n", .{hex}) catch unreachable;
        const deadline = absoluteDeadline(reply.deadline_ms);
        const budget: std.Io.Clock.Timestamp = .fromNow(io, .{
            .clock = .awake,
            .raw = .fromMilliseconds(web_write_budget_ms),
        });
        const write_deadline = if (deadline.raw.nanoseconds < budget.raw.nanoseconds) deadline else budget;
        try writeWebBytesUsing(io, self.fd, write_deadline, bytes, true, ReplySender{
            .mailbox = self,
            .scope = reply.scope,
        });
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.phase != .sending) return error.WebWriteCancelled;
        self.phase = .delivered;
    }

    fn absoluteDeadline(ms: u64) std.Io.Clock.Timestamp {
        return .{ .clock = .awake, .raw = .{ .nanoseconds = @as(i96, ms) * std.time.ns_per_ms } };
    }
};

fn stopWebSocket(fd: c_int) void {
    if (comptime bounded_web_write) {
        // AF_UNIX shutdown is sticky across duplicate descriptors. It
        // wakes poll and prevents any later send, including a retry that
        // had already passed a userspace cancellation check.
        _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
    }
}

/// Darwin AF_UNIX can ignore MSG_DONTWAIT on send. Temporarily set and
/// verify O_NONBLOCK on the original socket. The connection thread is its
/// sole reader/writer, and its shutdown alias shares these flags. Restore
/// them before returning to ordinary MCP; on failure close the flow.
fn enterWebWriteMode(fd: c_int) error{WebWriteFailed}!?c_int {
    if (comptime builtin.os.tag != .macos) return null;
    const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    const previous = std.c.fcntl(fd, std.c.F.GETFL);
    if (previous < 0) return error.WebWriteFailed;
    if (previous & nonblock != 0) return null;
    if (std.c.fcntl(fd, std.c.F.SETFL, previous | nonblock) < 0) return error.WebWriteFailed;
    const actual = std.c.fcntl(fd, std.c.F.GETFL);
    if (actual < 0 or actual & nonblock == 0) return error.WebWriteFailed;
    return previous;
}

fn restoreWebWriteMode(fd: c_int, previous: ?c_int) error{WebWriteFailed}!void {
    if (comptime builtin.os.tag != .macos) return;
    const flags = previous orelse return;
    if (std.c.fcntl(fd, std.c.F.SETFL, flags) < 0) return error.WebWriteFailed;
    if (std.c.fcntl(fd, std.c.F.GETFL) != flags) return error.WebWriteFailed;
}

const WebWriteError = error{ WebWriteTimeout, WebWriteCancelled, WebWriteFailed, WebHostEarlyInput };
const WebSendResult = union(enum) { written: usize, interrupted, backpressure };

/// The caller has enabled nonblocking writes for this socket.
fn sendWebNonblocking(fd: c_int, bytes: []const u8) WebWriteError!WebSendResult {
    const written = std.c.send(fd, bytes.ptr, bytes.len, web_send_flags);
    if (written > 0) return .{ .written = @intCast(written) };
    if (written == 0) return error.WebWriteFailed;
    return switch (std.c.errno(written)) {
        .INTR => .interrupted,
        .AGAIN => .backpressure,
        else => error.WebWriteFailed,
    };
}

fn writeWebBytes(
    io: std.Io,
    fd: c_int,
    cancelled: *const std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    bytes: []const u8,
) WebWriteError!void {
    const Sender = struct {
        io: std.Io,
        fd: c_int,
        cancelled: *const std.atomic.Value(bool),

        fn sendOnce(self: @This(), limit: std.Io.Clock.Timestamp, chunk: []const u8) WebWriteError!WebSendResult {
            if (self.cancelled.load(.acquire)) return error.WebWriteCancelled;
            if (limit.durationFromNow(self.io).raw.nanoseconds <= 0) return error.WebWriteTimeout;
            return sendWebNonblocking(self.fd, chunk);
        }
    };
    try writeWebBytesUsing(io, fd, deadline, bytes, false, Sender{ .io = io, .fd = fd, .cancelled = cancelled });
}

/// Backpressure waits only in poll against the original absolute deadline.
/// Each iteration delegates just one already nonblocking send.
fn writeWebBytesUsing(
    io: std.Io,
    fd: c_int,
    deadline: std.Io.Clock.Timestamp,
    bytes: []const u8,
    comptime monitor_input: bool,
    sender: anytype,
) WebWriteError!void {
    if (comptime !bounded_web_write) return error.WebWriteFailed;
    errdefer stopWebSocket(fd);
    const previous = try enterWebWriteMode(fd);
    var remaining = bytes;
    while (remaining.len != 0) {
        switch (try sender.sendOnce(deadline, remaining)) {
            .written => |written| {
                remaining = remaining[written..];
                continue;
            },
            .interrupted => continue,
            .backpressure => {},
        }

        const left_ns = deadline.durationFromNow(io).raw.nanoseconds;
        if (left_ns <= 0) return error.WebWriteTimeout;
        const wait_ms: c_int = @intCast(@min(@divFloor(left_ns - 1, std.time.ns_per_ms) + 1, std.math.maxInt(c_int)));
        const events = if (monitor_input) std.c.POLL.OUT | std.c.POLL.IN else std.c.POLL.OUT;
        var poll_fd: [1]std.c.pollfd = .{.{ .fd = fd, .events = events, .revents = 0 }};
        const ready = std.c.poll(&poll_fd, 1, wait_ms);
        if (ready < 0 and std.c.errno(ready) != .INTR) return error.WebWriteFailed;
    }
    try restoreWebWriteMode(fd, previous);
}

fn releaseSlot(self: *Server, index: usize) void {
    self.slots_mutex.lockUncancelable(self.io);
    defer self.slots_mutex.unlock(self.io);
    self.slots[index] = .{};
}

/// Wake every live connection and join its thread.
///
/// `shutdown`, not `close`. Shutting a socket down unblocks a thread parked
/// in read without invalidating the descriptor, so a thread that was also
/// about to write its answer gets an ordinary error instead of using a
/// closed descriptor. Each thread closes its own socket on the way out.
fn stopConnections(self: *Server) void {
    // Sized to the hard limit rather than to `self.slots.len`, and left on
    // the stack: this runs on the shutdown path, where an allocation that
    // fails would leave threads unjoined and the server freed under them.
    var threads: [limit_max_connections]?std.Thread = @splat(null);

    // **The shutdown happens under the lock, and that is deliberate.**
    // `connectionMain` clears its slot under this same lock *before* it
    // closes the handle, so anything found here while holding it is still
    // open. Moving the wake outside the lock -- which looks like the
    // ordinary "no syscalls under a mutex" tidy-up, and which I did once --
    // reintroduces exactly the use-after-close this lock exists to prevent.
    // The join below is outside it because a join is not touching a handle.
    self.slots_mutex.lockUncancelable(self.io);
    for (0..self.slots.len) |i| {
        if (self.slots[i].stream) |stream| transport.shutdownConn(stream, self.io);
        threads[i] = self.slots[i].thread;
    }
    self.slots_mutex.unlock(self.io);

    for (threads) |t| if (t) |thread| thread.join();

    // Only now that every thread has finished is it safe to forget them.
    self.slots_mutex.lockUncancelable(self.io);
    for (0..self.slots.len) |i| self.slots[i] = .{};
    self.verified_sessions.clearRetainingCapacity();
    self.slots_mutex.unlock(self.io);
}

/// True consumes the protocol choice, even on refusal or failure. A
/// selected host never falls through to the ordinary MCP handshake.
fn routeAcceptedWebHost(self: *Server, fd: c_int) bool {
    if (comptime builtin.os.tag != .macos) return false;
    const decide = self.submit.web_host_admission orelse return false;
    const listener_id = self.managedListenerId() orelse return true;
    if (!self.running.load(.acquire)) return true;
    const decision_deadline_ms = VerifiedWebHostMailbox.clockMs() +| 1_000;
    const offered: AcceptedWebHost = .{
        .listener_id = listener_id,
        .fd = fd,
        .decision_deadline_ms = decision_deadline_ms,
        .server = self,
    };
    const admission = decide(self.submit.ctx, offered);
    defer if (admission == .verified) admission.verified.hooks.release(admission.verified.hooks.context);

    const now_ms = VerifiedWebHostMailbox.clockMs();
    if (offered.remainingMs() == 0) return true;

    switch (admission) {
        .ordinary => return false,
        .reject => return true,
        .verified => |proof| {
            if (proof.fd != fd or proof.listener_id != listener_id or proof.approval_deadline_ms <= now_ms or
                self.submit.verified_web_host_event == null) return true;
            switch (proof.role) {
                .count => {},
                .dom => {
                    self.serveVerifiedDebug(.dom, proof) catch {};
                    return true;
                },
                .attach => {
                    self.serveVerifiedDebug(.attach, proof) catch {};
                    return true;
                },
            }
            const flow = VerifiedWebHostMailbox.createVerified(
                listener_id,
                fd,
                proof.approval_deadline_ms,
                proof.hooks,
            ) catch return true;
            defer flow.release();
            self.serveVerifiedWebHost(flow) catch {};
            return true;
        },
    }
}

/// Called after ordinary authentication has installed the exact slot identity.
pub fn observeAuthenticatedFlow(self: *Server, index: usize, flow: AuthenticatedFlow) void {
    const observe = self.submit.authenticated_flow orelse return;
    if (self.submit.authenticated_flow_end == null) {
        _ = observe(self.submit.authenticated_flow_ctx orelse self.submit.ctx, flow);
        return;
    }

    {
        self.slots_mutex.lockUncancelable(self.io);
        defer self.slots_mutex.unlock(self.io);
        const slot = &self.slots[index];
        const caller = slot.caller orelse return;
        if (self.listener_id != flow.listener_id or slot.connection_id != flow.id or
            slot.listens or caller.terminalId() != flow.terminal_id or
            slot.flow_observation != null or slot.session_epoch != null) return;
        slot.flow_observation = .{ .listener_id = flow.listener_id };
    }
    const registered = observe(self.submit.authenticated_flow_ctx orelse self.submit.ctx, flow);
    const ended = finish: {
        self.slots_mutex.lockUncancelable(self.io);
        defer self.slots_mutex.unlock(self.io);
        const slot = &self.slots[index];
        if (slot.connection_id != flow.id) return;
        const observation = if (slot.flow_observation) |*value| value else return;
        if (!registered) {
            slot.flow_observation = null;
            return;
        }
        observation.registered = true;
        break :finish if (observation.ended_while_registering) |reason| FlowObservation.end(slot, reason) else null;
    };
    if (ended) |event| {
        self.submit.callAuthenticatedFlowEnd(event);
    } else if (self.submit.authenticated_flow_ready) |ready| {
        ready(self.submit.authenticated_flow_ctx orelse self.submit.ctx, flow);
    }
}

fn connectionMain(self: *Server, index: usize) void {
    // This thread owns the socket and closes it, so no other thread can
    // close a descriptor while this one is still writing to it. Shutdown
    // only wakes it; the close happens here.
    const stream = stream: {
        self.slots_mutex.lockUncancelable(self.io);
        defer self.slots_mutex.unlock(self.io);
        break :stream self.slots[index].stream orelse return;
    };

    defer {
        // Take the socket out of the slot before closing it, under the same
        // lock shutdown uses. After this nobody else can find the
        // descriptor, so nobody can act on one this thread has closed.
        self.slots_mutex.lockUncancelable(self.io);
        // Whether this was an agent `agentPresent` counted, for the
        // `agent_gone` call below.
        const was_agent = !self.slots[index].listens and
            if (self.slots[index].caller) |c| c == .terminal else false;
        // The moment `agentPresent` stops counting it (#1534): set against
        // the moment the agent was seen to exit, this is how long a bare
        // shell was still answered as an agent.
        if (self.slots[index].caller) |c| switch (c) {
            .terminal => |tid| log.info("poltergeist: connection slot={d} for terminal={x} closed, listens={}", .{
                index, tid, self.slots[index].listens,
            }),
            .plugin => {},
        };
        const ended = FlowObservation.end(&self.slots[index], .connection_closed);
        self.slots[index].stream = null;
        // Same moment, same lock: the connection is over, so it no longer
        // speaks for anybody.
        self.slots[index].caller = null;
        self.slots[index].listens = false;
        self.slots[index].round = 0;
        self.slots[index].connection_id = null;
        self.slots[index].session_epoch = null;
        self.slots[index].sighting_len = 0;
        self.slots_mutex.unlock(self.io);
        if (ended) |event| self.submit.callAuthenticatedFlowEnd(event);
        // Outside the lock: the host's answer is to wake its own thread,
        // which asks `agentPresent`, which takes this lock.
        if (was_agent) self.submit.callAgentGone();

        stream.close(self.io);
        self.slots[index].finished.store(true, .release);
    }

    if (comptime builtin.os.tag == .macos) {
        if (self.routeAcceptedWebHost(stream.socket.handle)) return;
    }

    var read_buf: [max_request_bytes]u8 = undefined;
    var write_buf: [16 * 1024]u8 = undefined;
    var reader = stream.reader(self.io, &read_buf);
    var writer = stream.writer(self.io, &write_buf);

    // A connection says who it is once, before anything else.
    const shook = self.handshake(&reader, &writer) orelse return;
    const caller = shook.caller;
    const connection_id = nextWebIdentity(ConnectionId) orelse return;

    // Recorded, not just held: `agentPresent` is answered off this.
    const listener_id = authenticated: {
        self.slots_mutex.lockUncancelable(self.io);
        defer self.slots_mutex.unlock(self.io);
        const listening = self.listener_id orelse return;
        self.slots[index].round = if (shook.kind.listens()) 0 else switch (caller) {
            .terminal => |tid| self.roundFor(tid),
            .plugin => 0,
        };
        self.slots[index].caller = caller;
        self.slots[index].connection_id = connection_id;
        self.slots[index].listens = shook.kind.listens();
        self.slots[index].sighting_len = shook.sighting_len;
        @memcpy(self.slots[index].sighting[0..shook.sighting_len], shook.sighting[0..shook.sighting_len]);
        break :authenticated listening;
    };
    switch (caller) {
        .terminal => |tid| log.info("poltergeist: connection slot={d} for terminal={x} kind={t}", .{
            index, tid, shook.kind,
        }),
        .plugin => {},
    }

    // Who connected, read once: what lets a request's wait tell a client
    // that has gone from one that only stopped sending (`awaitAnswer`).
    const peer = transport.peerOf(stream);
    if (!shook.kind.listens()) {
        if (caller.terminalId()) |terminal_id| self.observeAuthenticatedFlow(index, .{
            .listener_id = listener_id,
            .id = connection_id,
            .terminal_id = terminal_id,
            .peer = peer,
            .observed_ms = if (comptime builtin.os.tag == .macos) VerifiedWebHostMailbox.clockMs() else 0,
        });
    }

    while (self.running.load(.acquire)) {
        // `takeDelimiter`, not `takeDelimiterExclusive`: the latter leaves
        // the newline in the buffer, so every call after the first returns
        // an empty slice without advancing and this loop spins forever.
        const line = (reader.interface.takeDelimiter('\n') catch return) orelse return;
        if (line.len == 0) continue;
        self.serveOne(index, stream, peer, &writer, caller, line) catch return;
    }
}

/// Read the opening line and check its token.
fn handshake(
    self: *Server,
    reader: *transport.Reader,
    writer: *transport.Writer,
) ?Shook {
    const line = (reader.interface.takeDelimiter('\n') catch return null) orelse return null;

    const token = parseAuthToken(self.alloc, line) orelse {
        if (isWebHostOpen(self.alloc, line)) {
            // The normal listener has no verified bootstrap identity for a
            // native host. Stop before allocating any consent request.
            writer.interface.writeAll("{\"ok\":false}\n") catch return null;
            writer.interface.flush() catch return null;
        } else {
            self.refuse(writer, "BadHandshake", "first line must be an auth request");
        }
        return null;
    };
    defer self.alloc.free(token);

    const caller = self.authenticate(token) orelse {
        self.refuse(writer, "BadToken", "token not recognised");
        return null;
    };

    wire.writeResponse(&writer.interface, .ok) catch return null;
    writer.interface.flush() catch return null;
    var shook: Shook = .{ .caller = caller, .kind = parseAuthKind(self.alloc, line) };
    shook.sighting_len = parseAuthSighting(self.alloc, line, &shook.sighting);
    return shook;
}

const Shook = struct {
    caller: Bus.Caller,
    kind: Kind,
    sighting: [max_sighting]u8 = undefined,
    sighting_len: u16 = 0,
};

/// `params.identity` of an `auth` request -- `{"pid":N,"env":{name:value}}`,
/// what a sidecar says of the program that started it (task 1635) --
/// checked and written back compactly into `out`. Returns how much was
/// written; 0 when there was none, or when any part of it is not what a
/// sidecar sends: a name that is not `[A-Z0-9_]`, a value that is not short
/// printable ASCII, too many of them. **All or nothing**, and never logged:
/// the values are only for the adapters that asked for them.
fn parseAuthSighting(alloc: Allocator, line: []const u8, out: *[max_sighting]u8) u16 {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{}) catch return 0;
    const params = switch (v) {
        .object => |o| switch (o.get("params") orelse return 0) {
            .object => |p| p,
            else => return 0,
        },
        else => return 0,
    };
    const identity = switch (params.get("identity") orelse return 0) {
        .object => |o| o,
        else => return 0,
    };
    var w: std.Io.Writer = .fixed(out);
    w.writeAll("{\"pid\":") catch return 0;
    switch (identity.get("pid") orelse .null) {
        .integer => |pid| if (pid > 0) w.print("{d}", .{pid}) catch return 0 else w.writeAll("null") catch return 0,
        else => w.writeAll("null") catch return 0,
    }
    // The sidecar's own pid (task 1667): when it started is what tells two
    // sessions of one CLI in one directory apart.
    w.writeAll(",\"self\":") catch return 0;
    switch (identity.get("self") orelse .null) {
        .integer => |pid| if (pid > 0) w.print("{d}", .{pid}) catch return 0 else w.writeAll("null") catch return 0,
        else => w.writeAll("null") catch return 0,
    }
    w.writeAll(",\"env\":{") catch return 0;
    if (identity.get("env")) |ev| {
        const env = switch (ev) {
            .object => |o| o,
            else => return 0,
        };
        if (env.count() > max_sighting_env) return 0;
        var it = env.iterator();
        var first = true;
        while (it.next()) |kv| {
            const value = switch (kv.value_ptr.*) {
                .string => |sv| sv,
                else => return 0,
            };
            if (!Plugin.AgentCli.validEnvName(kv.key_ptr.*) or !agent_cli.Sighting.validValue(value)) return 0;
            if (!first) w.writeAll(",") catch return 0;
            first = false;
            w.print("\"{s}\":\"{s}\"", .{ kv.key_ptr.*, value }) catch return 0;
        }
    }
    w.writeAll("}}") catch return 0;
    return @intCast(w.end);
}

/// What the agent connection from terminal `id` said about the program that
/// started it, in `arena`; `Sighting.none` when it said nothing or none is
/// connected.
pub fn sightingOf(self: *Server, arena: Allocator, id: Bus.Id) Allocator.Error!agent_cli.Sighting {
    var copy: [max_sighting]u8 = undefined;
    const len = len: {
        self.slots_mutex.lockUncancelable(self.io);
        defer self.slots_mutex.unlock(self.io);
        for (self.slots) |*slot| {
            const caller = slot.caller orelse continue;
            if (slot.listens) continue;
            switch (caller) {
                .terminal => |tid| if (tid == id and slot.sighting_len > 0) {
                    @memcpy(copy[0..slot.sighting_len], slot.sighting[0..slot.sighting_len]);
                    break :len slot.sighting_len;
                },
                .plugin => {},
            }
        }
        return .none;
    };
    return parseSighting(arena, copy[0..len]);
}

/// The program the agent connected from in this terminal said it was --
/// its sidecar's parent -- or null when no agent is connected there or it
/// said nothing (task 1668). Allocates nothing: asked on every heartbeat.
pub fn agentPid(self: *Server, id: Bus.Id) ?u64 {
    var buf: [4 * max_sighting]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const s = self.sightingOf(fba.allocator(), id) catch return null;
    return s.pid;
}

/// Read back what `parseAuthSighting` wrote.
fn parseSighting(arena: Allocator, text: []const u8) Allocator.Error!agent_cli.Sighting {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, try arena.dupe(u8, text), .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .none,
    };
    const obj = switch (v) {
        .object => |o| o,
        else => return .none,
    };
    const pid: ?u64 = switch (obj.get("pid") orelse .null) {
        .integer => |p| if (p > 0) @intCast(p) else null,
        else => null,
    };
    const self_pid: ?u64 = switch (obj.get("self") orelse .null) {
        .integer => |p| if (p > 0) @intCast(p) else null,
        else => null,
    };
    var env: std.ArrayList([2][]const u8) = .empty;
    if (obj.get("env")) |ev| if (ev == .object) {
        var it = ev.object.iterator();
        while (it.next()) |kv| if (kv.value_ptr.* == .string) {
            try env.append(arena, .{ kv.key_ptr.*, kv.value_ptr.string });
        };
    };
    return .{ .pid = pid, .sidecar = self_pid, .env = try env.toOwnedSlice(arena) };
}

/// `params.kind` of an `auth` request, read the way `Kind` says: absent,
/// not a string, or not a word this build knows, it is an agent.
fn parseAuthKind(alloc: Allocator, line: []const u8) Kind {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();

    const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{}) catch return .agent;
    const obj = switch (v) {
        .object => |o| o,
        else => return .agent,
    };
    const params = switch (obj.get("params") orelse return .agent) {
        .object => |o| o,
        else => return .agent,
    };
    const word = switch (params.get("kind") orelse return .agent) {
        .string => |s| s,
        else => return .agent,
    };
    return std.meta.stringToEnum(Kind, word) orelse .agent;
}

/// This only selects the denial envelope. It confers no transport identity.
fn isWebHostOpen(alloc: Allocator, line: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{}) catch return false;
    if (value != .object) return false;
    const method = value.object.get("method") orelse return false;
    return method == .string and std.mem.eql(u8, method.string, "web_host_open");
}

/// Pull `params.token` out of an `auth` request without going through the
/// rpc surface, which deliberately has no idea tokens exist.
fn parseAuthToken(alloc: Allocator, line: []const u8) ?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();

    const v = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        line,
        .{},
    ) catch return null;

    const obj = switch (v) {
        .object => |o| o,
        else => return null,
    };

    const method = switch (obj.get("method") orelse return null) {
        .string => |s| s,
        else => return null,
    };
    if (!std.mem.eql(u8, method, "auth")) return null;

    const params = switch (obj.get("params") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const token = switch (params.get("token") orelse return null) {
        .string => |s| s,
        else => return null,
    };

    return alloc.dupe(u8, token) catch null;
}

fn serveOne(
    self: *Server,
    index: usize,
    stream: transport.Conn,
    peer: ?transport.Peer,
    writer: *transport.Writer,
    caller: Bus.Caller,
    line: []const u8,
) !void {
    // The request is parsed straight into the pending's arena, so anything
    // it points at lives exactly as long as the pending does. Parsing into
    // a local arena instead would leave the app holding slices into memory
    // this function had already freed.
    const pending = try self.alloc.create(Pending);
    pending.* = .{
        .alloc = self.alloc,
        .caller = caller,
        .request = undefined,
        .arena = .init(self.alloc),
    };

    // Ours to release however this goes; the app takes its own before the
    // request is handed over.
    defer pending.release();

    pending.request = wire.parseRequestLeaky(
        pending.arena.allocator(),
        line,
    ) catch |err| {
        const code, const message = switch (err) {
            error.Malformed => .{ "Malformed", "could not read that as a request" },
            error.UnknownMethod => .{ "UnknownMethod", "no such method" },
            error.BadParams => .{ "BadParams", "a parameter is missing or the wrong type" },
            error.OutOfMemory => .{ "OutOfMemory", "out of memory" },
        };

        self.refuse(writer, code, message);
        return;
    };

    const browser_read = pending.request == .domSummary or pending.request == .web_debug;
    const web_read = pending.request == .web_status or pending.request == .web_diagnose or browser_read;
    if (web_read and (!bounded_web_write or !self.web_write_supported or
        (browser_read and builtin.os.tag != .macos)))
    {
        try wire.writeResponse(&writer.interface, .{ .failed = .{
            .code = "WebDebuggerUnsupported",
            .message = "Web Debugger reads are unavailable on this transport",
        } });
        try writer.interface.flush();
        return;
    }
    if (browser_read) {
        const approval_ms: u64 = if (browserInteraction(pending.request)) WebDom.approval_ms else 0;
        pending.browser_deadline_ms = DebugFlow.now() +| (WebDom.read_ms + approval_ms);
    }
    try self.trackInflight(pending);
    if (web_read) self.beginWebRead(index, pending);

    pending.retain();
    self.submit.call(pending);
    const gone = struct {
        conn: transport.Conn,
        peer: ?transport.Peer,
        pub fn ask(g: @This()) bool {
            return transport.peerGone(g.conn, g.peer);
        }
    }{ .conn = stream, .peer = peer };
    const peer_gone = awaitAnswer(self.io, pending, if (browser_read) 20 else peer_check_ms, gone) == .peer_gone;
    if (peer_gone) {
        switch (caller) {
            .terminal => |tid| log.info("poltergeist: terminal={x} went away while its request was unanswered; its slot is let go", .{tid}),
            .plugin => |pl| log.info("poltergeist: plugin {s} went away while its request was unanswered; its slot is let go", .{pl.key}),
        }
    }
    self.untrackInflight(pending);

    var bound_web_read = pending.web_session_generation != null;
    defer if (bound_web_read) self.endWebRead(index, pending) catch {};
    if (web_read) {
        if (peer_gone) return error.PeerGone;
        if (comptime bounded_web_write) {
            var deadline: std.Io.Clock.Timestamp = .fromNow(self.io, .{
                .clock = .awake,
                .raw = .fromMilliseconds(web_write_budget_ms),
            });
            const fd = stream.socket.handle;
            errdefer stopWebSocket(fd);
            if (bound_web_read) {
                const duplicate = std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
                if (duplicate < 0) return error.WebWriteFailed;
                pending.web_send_fd = duplicate;
            }
            var response = (if (bound_web_read) self.webResponseForSend(index, pending) else pending.response) orelse
                web_session_unauthorized;
            if (pending.browser_deadline_ms) |request_cutoff| {
                const execution_cutoff = pending.browser_execution_deadline_ms.load(.acquire);
                const cutoff = if (execution_cutoff == 0) request_cutoff else @min(request_cutoff, execution_cutoff);
                if (response == .json) {
                    if (DebugFlow.now() >= cutoff) {
                        response = browserTimeout(pending);
                    } else {
                        deadline.raw.nanoseconds = @min(deadline.raw.nanoseconds, VerifiedWebHostMailbox.absoluteDeadline(cutoff).raw.nanoseconds);
                    }
                }
            }
            var buffer: [WebAttach.result_limit + 64]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            try wire.writeResponse(&out, response);
            if (pending.browser_reply_flow != null and response == .json) {
                try writeWebBytesUsing(self.io, fd, deadline, out.buffered(), false, DebugSend{
                    .io = self.io,
                    .fd = fd,
                    .flow = pending.browser_reply_flow,
                    .id = null,
                    .cancelled = &pending.web_send_cancelled,
                });
            } else {
                try writeWebBytes(self.io, fd, &pending.web_send_cancelled, deadline, out.buffered());
            }
            if (comptime builtin.is_test) {
                if (self.after_web_write) |after| after(self.submit.ctx);
            }
            if (bound_web_read) {
                bound_web_read = false;
                try self.endWebRead(index, pending);
            }
            return;
        }
    }
    const response = pending.response orelse {
        self.refuse(writer, "NoResponse", "the terminal produced no answer");
        return;
    };

    try wire.writeResponse(&writer.interface, response);
    try writer.interface.flush();
}

/// How often a thread waiting for the app's answer looks to see whether its
/// client is still there. A second: nothing it answers is in a hurry once
/// the client has gone, and a client that is still there is never kept
/// waiting by it -- the answer wakes the wait at once.
const peer_check_ms = 1000;

/// How a wait for the app's answer ended.
const Waited = enum { answered, peer_gone };

/// Wait for `pending` to be answered, looking every `interval_ms` to see
/// whether the client is still there (task 1727).
///
/// **Before this the wait had no end but the answer**, and an app that
/// never answered held the connection's slot for good: on the person's own
/// Polter all 64 were found held, about half by clients long gone (#1685).
/// A client that has gone is answered here instead -- `complete` with
/// `PeerGone`, the same early answer `Server.stop` gives -- which ends the
/// wait and so lets the slot go; the app's answer, when it comes, finds the
/// request settled and changes nothing (`complete` counts once).
///
/// **A client that is there is never cut short, however long the app
/// takes**: some answers are meant to be slow (`persona_wait`, a
/// screenshot, `task_assign`), and what decides is the client, never the
/// clock. `gone.ask()` is `transport.peerGone`, which says yes only when it
/// is sure.
fn awaitAnswer(io: std.Io, pending: *Pending, interval_ms: i64, gone: anytype) Waited {
    var cut = false;
    while (true) {
        pending.done.waitTimeout(io, .{ .duration = .{
            .raw = .fromMilliseconds(interval_ms),
            .clock = .awake,
        } }) catch {
            // Timed out, woken for nothing, or asked to cancel: none of
            // them is an answer. Look at the client, and wait again -- if
            // it has gone, answer it here, which sets `done` and so ends
            // the next wait at once. Whether this answer is the one that
            // counted is `settle`'s to say: the app may have answered in
            // between.
            if (gone.ask() and pending.settle(io, .{ .failed = .{
                .code = "PeerGone",
                .message = "the client went away before the answer came",
            } })) cut = true;
            if (pending.browser_deadline_ms) |deadline| {
                if (DebugFlow.now() >= deadline) pending.complete(io, browserTimeout(pending));
            }
            continue;
        };
        return if (cut) .peer_gone else .answered;
    }
}

fn refuse(
    self: *Server,
    writer: *transport.Writer,
    code: []const u8,
    message: []const u8,
) void {
    _ = self;
    wire.writeResponse(&writer.interface, .{ .failed = .{
        .code = code,
        .message = message,
    } }) catch return;
    writer.interface.flush() catch return;
}

/// Say why, on a connection that will never get a slot.
///
/// **`refuse` needs a `transport.Writer`, and the accept loop only has the
/// raw stream** -- which is why this path skipped it and closed in silence
/// for as long as it existed. The buffer is a local because the connection
/// is over the moment this returns: nothing on the other side is going to
/// send anything else, and nothing here is going to read it.
///
/// The code is what the client matches on, so it is a fixed string and not
/// a sentence. The sentence is in `cli/mcp.zig`, where it can be written for
/// somebody who is not reading this file.
fn refuseFull(self: *Server, stream: transport.Conn) void {
    var buf: [512]u8 = undefined;
    var writer = stream.writer(self.io, &buf);
    self.refuse(
        &writer,
        full_refusal_code,
        "every agent slot on this socket is in use",
    );
}

/// What `+mcp` matches on to know it was turned away for this reason and
/// not another. Changing it changes a protocol, so both ends are named
/// here: `cli/mcp.zig` reads it, `a-refusal-says-which-one.py` holds them
/// together.
pub const full_refusal_code = "AgentsFull";

/// Where this process's socket lives.
///
/// The name carries random bytes rather than the pid. It is one fewer thing
/// leaked into a path other processes can list, and two Ghostty processes
/// -- or one restarted after a crash that left its socket behind -- cannot
/// collide.
/// The names this sweep will consider. `defaultPath` writes them, and
/// nothing else in the state directory looks like this.
const socket_prefix = "polter-";
const socket_suffix = ".sock";

fn isSocketName(name: []const u8) bool {
    return name.len > socket_prefix.len + socket_suffix.len and
        std.mem.startsWith(u8, name, socket_prefix) and
        std.mem.endsWith(u8, name, socket_suffix);
}

/// What a probe of a socket path found.
const Liveness = enum {
    /// The kernel refused the connection: the file is a socket and there is
    /// no listener behind it. This is the only answer that permits deleting.
    dead,

    /// Someone answered, or the answer was not one we understand. Either
    /// way the file stays.
    keep,
};

/// Ask the kernel whether anything is listening on `path`.
///
/// The judgement has to be "nobody answers", never "the file is old". A
/// running Polter's socket is an ordinary zero-byte file with an ordinary
/// mtime, indistinguishable on disk from a socket left by a process that
/// died in August. The only thing that tells them apart is connecting.
///
/// The default is to keep. Deleting a live instance's socket would cut
/// every agent it hosts off from the app mid-sentence, while keeping a dead
/// file costs nothing but a line in a directory listing -- so anything we
/// do not positively understand counts as alive.
///
/// This connects and immediately closes, which a live server sees as a
/// client that hung up before the handshake: `handshake` reads no line,
/// returns null, and the connection thread exits without logging or
/// answering. No request is submitted and nothing is left held.
fn probe(path: []const u8) Liveness {
    // Windows has unix sockets but not this syscall surface. It has also
    // never accumulated the sockets this sweep exists to remove, since a
    // socket file there is not left behind the same way.
    if (builtin.os.tag == .windows) return .keep;
    if (!net.has_unix_sockets) return .keep;

    var addr: posix.sockaddr.un = std.mem.zeroes(posix.sockaddr.un);
    addr.family = posix.AF.UNIX;

    // No room for the path and its terminator means this cannot be an
    // address anyone bound, so there is nothing to ask about.
    if (path.len + 1 > addr.path.len) return .keep;
    @memcpy(addr.path[0..path.len], path);
    const addr_len: posix.socklen_t =
        @intCast(@offsetOf(posix.sockaddr.un, "path") + path.len + 1);

    const fd = posix.system.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    if (posix.errno(fd) != .SUCCESS) return .keep;
    const sock: posix.socket_t = @intCast(fd);
    defer _ = posix.system.close(sock);

    while (true) {
        const rc = posix.system.connect(sock, @ptrCast(&addr), addr_len);
        switch (posix.errno(rc)) {
            .SUCCESS => return .keep,
            .INTR => continue,

            // Nobody is behind the path. Note `NOENT` is not in this list:
            // the file went away between the listing and the probe, so
            // there is nothing left to delete and no reason to try.
            .CONNREFUSED => return .dead,

            // Everything else -- a permission error, a socket type we did
            // not expect, an errno this platform spells differently -- is
            // an answer we cannot read, and an unreadable answer is not
            // evidence that the far end is gone.
            else => return .keep,
        }
    }
}

/// Remove the sockets in `dir_path` that nothing is listening on.
///
/// Run once at startup, before this process binds its own path. A socket
/// file does not disappear when the process that bound it dies, so a
/// machine that has run Polter a few dozen times accumulates a few dozen
/// of them, and the state directory stops being somewhere a person can
/// find `chat/` or `session.json`.
///
/// Failures are logged and skipped rather than reported: a state directory
/// that could not be tidied is not a reason to refuse to open the socket.
pub fn sweepStale(alloc: Allocator, io: std.Io, dir_path: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| {
        log.debug("poltergeist: no state directory to sweep err={}", .{err});
        return;
    };
    defer dir.close(io);

    // Names are collected first and deleted after. Removing entries while
    // the directory cursor is still walking them is not defined to be
    // safe, and the cost of being wrong is skipping a name -- which here
    // would mean skipping the live one's neighbours, silently.
    var stale: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (stale.items) |name| alloc.free(name);
        stale.deinit(alloc);
    }

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!isSocketName(entry.name)) continue;

        // `readdir` can report `unknown` on some filesystems, so confirm
        // with a stat. Symlinks are not followed: a link that happens to
        // point at a live socket is still not a file we put here.
        const kind = if (entry.kind != .unknown) entry.kind else k: {
            const st = dir.statFile(io, entry.name, .{
                .follow_symlinks = false,
            }) catch continue;
            break :k st.kind;
        };
        if (kind != .unix_domain_socket) continue;

        var buf: [net.UnixAddress.max_len]u8 = undefined;
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{
            dir_path,
            entry.name,
        }) catch continue;
        if (probe(full) != .dead) continue;

        const owned = alloc.dupe(u8, entry.name) catch continue;
        stale.append(alloc, owned) catch {
            alloc.free(owned);
            continue;
        };
    }

    for (stale.items) |name| {
        dir.deleteFile(io, name) catch |err| {
            log.warn("poltergeist: could not remove a dead socket name={s} err={}", .{ name, err });
            continue;
        };
        log.info("poltergeist: removed a dead socket name={s}", .{name});
    }
}

pub fn defaultPath(alloc: Allocator, io: std.Io, state_dir: []const u8) Allocator.Error![]u8 {
    return transport.defaultName(alloc, io, state_dir);
}

/// Connect to a server, for the clients that are not this process.
pub fn connect(io: std.Io, path: []const u8) !transport.Conn {
    return transport.connect(io, path);
}

// -- tests ------------------------------------------------------------------

const testing = std.testing;

test {
    // Zig only analyses what is referenced, and almost everything here is
    // reached from a thread rather than from a test. Without this the
    // socket and threading code would never be type-checked at all.
    testing.refAllDecls(@This());
}

test "Server sighting: only plain names and short printable values come through, all or nothing (task 1635)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buf: [max_sighting]u8 = undefined;

    const good =
        \\{"method":"auth","params":{"token":"t","identity":{"pid":77,"env":{"CLAUDECODE":"1","CLAUDE_CODE_SESSION_ID":"0b1d1c35-5e33-4b5e-9f8c-1a2b3c4d5e6f"}}}}
    ;
    const n = parseAuthSighting(testing.allocator, good, &buf);
    try testing.expect(n > 0);
    const s = try parseSighting(arena.allocator(), buf[0..n]);
    try testing.expectEqual(@as(?u64, 77), s.pid);
    try testing.expectEqualStrings("1", s.get("CLAUDECODE").?);
    try testing.expectEqualStrings("0b1d1c35-5e33-4b5e-9f8c-1a2b3c4d5e6f", s.get("CLAUDE_CODE_SESSION_ID").?);

    for ([_][]const u8{
        // None.
        \\{"method":"auth","params":{"token":"t"}}
        ,
        // A name that is not one.
        \\{"method":"auth","params":{"token":"t","identity":{"pid":1,"env":{"path":"x"}}}}
        ,
        // A value with a control character, or a quote.
        \\{"method":"auth","params":{"token":"t","identity":{"pid":1,"env":{"A":"x\ny"}}}}
        ,
        \\{"method":"auth","params":{"token":"t","identity":{"pid":1,"env":{"A":"x\"y"}}}}
        ,
        // Not text.
        \\{"method":"auth","params":{"token":"t","identity":{"pid":1,"env":{"A":3}}}}
        ,
    }) |line| try testing.expectEqual(@as(u16, 0), parseAuthSighting(testing.allocator, line, &buf));
}

test "an auth line yields its token" {
    const token = parseAuthToken(testing.allocator,
        \\{"method":"auth","params":{"token":"abc"}}
    ) orelse return error.TestExpectedToken;
    defer testing.allocator.free(token);
    try testing.expectEqualStrings("abc", token);
}

test "anything but an auth line is refused" {
    try testing.expect(parseAuthToken(testing.allocator, "not json") == null);
    try testing.expect(parseAuthToken(testing.allocator,
        \\{"method":"me"}
    ) == null);
    try testing.expect(parseAuthToken(testing.allocator,
        \\{"method":"auth"}
    ) == null);
    try testing.expect(parseAuthToken(testing.allocator,
        \\{"method":"auth","params":{}}
    ) == null);
    try testing.expect(parseAuthToken(testing.allocator,
        \\{"method":"auth","params":{"token":42}}
    ) == null);
}

test "a token is long enough to be worth having" {
    // 32 random bytes. Short enough tokens invite guessing even on a
    // socket only the owner can open.
    try testing.expectEqual(@as(usize, 64), token_len);
    try testing.expect(token_bytes >= 16);
}

test "two socket paths in the same directory do not collide" {
    const io = std.Io.Threaded.global_single_threaded.io();

    const a = try defaultPath(testing.allocator, io, "/run/user/1000/ghostty");
    defer testing.allocator.free(a);
    const b = try defaultPath(testing.allocator, io, "/run/user/1000/ghostty");
    defer testing.allocator.free(b);

    // **The test was wrong here, not the product.** It asserted a Unix
    // socket path on every system, and on Windows `defaultName` ignores the
    // directory it is handed and answers `\\.\pipe\polter-<hex>`. That is
    // deliberate and is written down next to it: a pipe name lives in a
    // kernel namespace, so there is no directory for it to be in and nothing
    // to unlink afterwards.
    //
    // The shapes are asserted separately rather than dropped, because on
    // each system the shape is a real property -- "it is in the directory it
    // was given" is what stops two Ghostty users colliding on POSIX, and it
    // is not a claim that can even be made on Windows. **Both arms run**;
    // this is not a guard that skips one platform and quietly never retires.
    switch (builtin.os.tag) {
        .windows => try testing.expect(std.mem.startsWith(u8, a, "\\\\.\\pipe\\polter-")),
        else => {
            try testing.expect(std.mem.startsWith(u8, a, "/run/user/1000/ghostty/polter-"));
            try testing.expect(std.mem.endsWith(u8, a, ".sock"));
        },
    }

    // The one thing both systems owe, and the thing the test is named for.
    try testing.expect(!std.mem.eql(u8, a, b));
}

// Task 1727: a request's wait lets the slot go when its client has gone,
// and only then. A real unix socket and a real child process on the other
// end, so `peerOf` and `peerGone` are the system's answers and not a
// stand-in's.
const PeerTest = struct {
    const Mode = enum {
        /// Send the request and exit when told: the client has gone.
        exits,
        /// Send the request and exit at once, before its connection is
        /// looked at.
        exits_at_once,
        /// Send the request, shut down the writing half as macOS's
        /// `nc -U` does when its input ends, and wait for the answer.
        half_closes,
        /// Send the request and wait for the answer, connection open.
        waits,
    };

    listener: transport.Listener,
    path: [:0]const u8,
    conn: transport.Conn,
    child: std.c.pid_t,
    /// The answer the child read, sent back over this pipe.
    from_child: std.c.fd_t,
    /// Closed to let an `.exits` child go: it is alive when its connection
    /// is looked at, as a client that dies later is.
    to_child: std.c.fd_t,

    fn start(alloc: Allocator, io: std.Io, mode: Mode) !PeerTest {
        var raw: [4]u8 = undefined;
        io.random(&raw);
        const path = try std.fmt.allocPrintSentinel(alloc, "/tmp/p1727-{x}.sock", .{&raw}, 0);
        errdefer alloc.free(path);
        var listener = try transport.bind(alloc, io, path);
        errdefer listener.deinit(io);

        // Everything the child needs is made before the fork: after it the
        // child may only make system calls.
        var addr: std.c.sockaddr.un = .{ .family = std.c.AF.UNIX, .path = undefined };
        @memset(&addr.path, 0);
        @memcpy(addr.path[0..path.len], path);
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return error.Pipe;
        var go: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&go) != 0) return error.Pipe;

        const pid = std.c.fork();
        if (pid == 0) {
            _ = std.c.close(fds[0]);
            _ = std.c.close(go[1]);
            const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
            if (fd < 0) std.c._exit(2);
            if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) std.c._exit(3);
            const req = "{\"method\":\"me\"}\n";
            _ = std.c.write(fd, req, req.len);
            switch (mode) {
                .exits_at_once => std.c._exit(0),
                .exits => {
                    var b: [1]u8 = undefined;
                    _ = std.c.read(go[0], &b, 1);
                    std.c._exit(0);
                },
                .half_closes => _ = std.c.shutdown(fd, std.c.SHUT.WR),
                .waits => {},
            }
            var buf: [256]u8 = undefined;
            var got: usize = 0;
            while (got < buf.len) {
                const n = std.c.read(fd, buf[got..].ptr, buf.len - got);
                if (n <= 0) break;
                got += @intCast(n);
                if (std.mem.indexOfScalar(u8, buf[0..got], '\n') != null) break;
            }
            _ = std.c.write(fds[1], &buf, got);
            std.c._exit(0);
        }
        _ = std.c.close(fds[1]);
        _ = std.c.close(go[0]);
        if (pid < 0) return error.Fork;

        const conn = try listener.accept(io);
        // The request, read off the socket as the connection loop would:
        // what is left to peek at is whatever comes after it.
        var line: [64]u8 = undefined;
        var got: usize = 0;
        while (std.mem.indexOfScalar(u8, line[0..got], '\n') == null) {
            const n = std.c.recv(conn.socket.handle, line[got..].ptr, line.len - got, 0);
            if (n <= 0) return error.NoRequest;
            got += @intCast(n);
        }
        return .{ .listener = listener, .path = path, .conn = conn, .child = pid, .from_child = fds[0], .to_child = go[1] };
    }

    fn stop(t: *PeerTest, alloc: Allocator, io: std.Io) void {
        t.conn.close(io);
        t.listener.deinit(io);
        transport.unlink(io, t.path);
        alloc.free(t.path);
        _ = std.c.close(t.from_child);
        if (t.to_child >= 0) _ = std.c.close(t.to_child);
        // Never `waitpid(-1)`: that would wait for any child of the test
        // process at all.
        if (t.child > 0) _ = std.c.waitpid(t.child, null, 0);
    }

    fn gone(t: *const PeerTest, peer: ?transport.Peer, io: std.Io, p: *Pending, asks: *usize) Gone {
        return .{ .conn = t.conn, .peer = peer, .io = io, .pending = p, .asks = asks };
    }

    /// `transport.peerGone`, and a limit: a wait that has looked 200 times
    /// (about four seconds at 20 ms) is ended by the test itself, with an
    /// answer no assertion accepts -- so a wait that would never end is a
    /// red test and not a hung one.
    const Gone = struct {
        conn: transport.Conn,
        peer: ?transport.Peer,
        io: std.Io,
        pending: *Pending,
        asks: *usize,
        pub fn ask(g: @This()) bool {
            g.asks.* += 1;
            if (g.asks.* > 200) {
                _ = g.pending.settle(g.io, .{ .failed = .{ .code = "TestGaveUp", .message = "waited too long" } });
                return false;
            }
            return transport.peerGone(g.conn, g.peer);
        }
    };

    fn newPending(alloc: Allocator) !*Pending {
        const p = try alloc.create(Pending);
        p.* = .{ .alloc = alloc, .caller = .{ .terminal = 1 }, .request = undefined, .arena = .init(alloc) };
        return p;
    }

    /// The app's side: answer after `ms`, once, and drop its reference.
    fn answerLater(io: std.Io, p: *Pending, ms: i64, counted: *std.atomic.Value(bool)) void {
        std.Io.sleep(io, .fromMilliseconds(ms), .awake) catch {};
        counted.store(p.settle(io, .{ .failed = .{ .code = "FromApp", .message = "the app's answer" } }), .release);
        p.release();
    }

    /// Run `awaitAnswer` on a thread of its own and give it `limit_ms`:
    /// null when it had not returned by then. A wait that never ends is then
    /// a red assertion, not a hung test -- it is ended here, with an answer
    /// no assertion accepts, so its thread can be joined.
    fn waitAtMost(io: std.Io, p: *Pending, looks: Gone, limit_ms: i64) ?Waited {
        // 0 while it waits; then 1 + the `Waited` it returned.
        const Run = struct {
            fn main(i: std.Io, pend: *Pending, g: Gone, out: *std.atomic.Value(u8)) void {
                out.store(1 + @as(u8, @intFromEnum(awaitAnswer(i, pend, 20, g))), .release);
            }
        };
        var out: std.atomic.Value(u8) = .init(0);
        const t = std.Thread.spawn(.{}, Run.main, .{ io, p, looks, &out }) catch return null;
        var waited_ms: i64 = 0;
        while (out.load(.acquire) == 0 and waited_ms < limit_ms) : (waited_ms += 10) {
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
        }
        const ended = out.load(.acquire) != 0;
        if (!ended) _ = p.settle(io, .{ .failed = .{ .code = "TestGaveUp", .message = "the wait did not end" } });
        t.join();
        return if (ended) @enumFromInt(out.load(.acquire) - 1) else null;
    }

    fn appAnswer(p: *const Pending) ?[]const u8 {
        const r = p.response orelse return null;
        return switch (r) {
            .failed => |f| f.code,
            else => null,
        };
    }
};

test "1727: a client that has exited lets its slot go, and its request is answered once" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try PeerTest.start(alloc, io, .exits);
    defer t.stop(alloc, io);
    const peer = transport.peerOf(t.conn);
    try testing.expect(peer.? == .process and peer.?.process.started != null);
    // Now it exits, and is collected: gone from the process table.
    _ = std.c.close(t.to_child);
    t.to_child = -1;
    _ = std.c.waitpid(t.child, null, 0);
    t.child = -1;

    const p = try PeerTest.newPending(alloc);
    defer p.release();
    p.retain();
    var asks: usize = 0; // the app's, which never answers until after

    // Its client has gone: the wait must end, and soon. Five seconds is
    // two hundred and fifty looks at 20 ms.
    const waited = PeerTest.waitAtMost(io, p, t.gone(peer, io, p, &asks), 5000);
    try testing.expectEqual(@as(?Waited, .peer_gone), waited);
    try testing.expectEqualStrings("PeerGone", PeerTest.appAnswer(p).?);

    // The app answers late: it does not count, and changes nothing.
    try testing.expect(!p.settle(io, .{ .failed = .{ .code = "FromApp", .message = "late" } }));
    try testing.expectEqualStrings("PeerGone", PeerTest.appAnswer(p).?);
    p.release();
}

test "1727: a client that only shut down its writing half is waited for, and gets the answer" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try PeerTest.start(alloc, io, .half_closes);
    defer t.stop(alloc, io);
    const peer = transport.peerOf(t.conn);

    const p = try PeerTest.newPending(alloc);
    defer p.release();
    p.retain();
    var asks: usize = 0;
    var counted: std.atomic.Value(bool) = .init(false);
    // Long enough for the wait to look at a client whose read side has
    // ended, several times over.
    const app = try std.Thread.spawn(.{}, PeerTest.answerLater, .{ io, p, 200, &counted });
    const waited = awaitAnswer(io, p, 20, t.gone(peer, io, p, &asks));
    app.join();
    try testing.expectEqual(Waited.answered, waited);
    try testing.expect(counted.load(.acquire));
    try testing.expectEqualStrings("FromApp", PeerTest.appAnswer(p).?);

    // And it still reaches the client.
    const reply = "{\"ok\":true}\n";
    try testing.expectEqual(@as(isize, reply.len), std.c.write(t.conn.socket.handle, reply, reply.len));
    var buf: [64]u8 = undefined;
    const n = std.c.read(t.from_child, &buf, buf.len);
    try testing.expectEqualStrings(reply, buf[0..@intCast(@max(n, 0))]);
}

test "1727: a client that is still there is not cut short by a slow answer" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try PeerTest.start(alloc, io, .waits);
    defer t.stop(alloc, io);
    const peer = transport.peerOf(t.conn);

    const p = try PeerTest.newPending(alloc);
    defer p.release();
    p.retain();
    var asks: usize = 0;
    var counted: std.atomic.Value(bool) = .init(false);
    const app = try std.Thread.spawn(.{}, PeerTest.answerLater, .{ io, p, 200, &counted });
    const waited = awaitAnswer(io, p, 20, t.gone(peer, io, p, &asks));
    app.join();
    try testing.expectEqual(Waited.answered, waited);
    try testing.expect(counted.load(.acquire));
    try testing.expectEqualStrings("FromApp", PeerTest.appAnswer(p).?);

    const reply = "{\"ok\":true}\n";
    _ = std.c.write(t.conn.socket.handle, reply, reply.len);
    var buf: [64]u8 = undefined;
    const n = std.c.read(t.from_child, &buf, buf.len);
    try testing.expectEqualStrings(reply, buf[0..@intCast(@max(n, 0))]);
}

test "1727: a client that exited before its connection was looked at is gone too" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try PeerTest.start(alloc, io, .exits_at_once);
    defer t.stop(alloc, io);
    _ = std.c.waitpid(t.child, null, 0);
    t.child = -1;
    // That it had already gone by then is all there is to know of it, and
    // that is an answer, not "cannot tell".
    const peer = transport.peerOf(t.conn);
    try testing.expect(peer != null);
    try testing.expect(peer.? == .disconnected);

    const p = try PeerTest.newPending(alloc);
    defer p.release();
    p.retain();
    var asks: usize = 0;
    try testing.expectEqual(@as(?Waited, .peer_gone), PeerTest.waitAtMost(io, p, t.gone(peer, io, p, &asks), 5000));
    try testing.expect(!p.settle(io, .{ .failed = .{ .code = "FromApp", .message = "late" } }));
    p.release();
}

test "1731: the slots running out is said once, however many are turned away, and again only after one was free" {
    var g: FullGate = .{};
    const first = g.refused(1_000);
    try testing.expect(first.alert);
    try testing.expectEqual(@as(?u64, 1), first.log);
    // Fifty more inside the minute: nothing said, nothing logged.
    var i: usize = 0;
    while (i < 50) : (i += 1) {
        const v = g.refused(1_000 + @as(i64, @intCast(i)) * 100);
        try testing.expect(!v.alert);
        try testing.expectEqual(@as(?u64, null), v.log);
    }
    // A minute on: one line, counting what was turned away since -- and
    // still nothing said to the person.
    const later = g.refused(61_000);
    try testing.expect(!later.alert);
    try testing.expectEqual(@as(?u64, 51), later.log);
    // A slot comes free: how many were turned away in all, and the next
    // time it fills is said again.
    try testing.expectEqual(@as(?u64, 52), g.room());
    try testing.expectEqual(@as(?u64, null), g.room());
    const again = g.refused(62_000);
    try testing.expect(again.alert);
    try testing.expectEqual(@as(?u64, 1), again.log);
}

test "3928: Web Debugger session binding is per authenticated connection" {
    var slots: [2]Slot = @splat(.{});
    var server: Server = .{
        .alloc = testing.allocator,
        .io = testing.io,
        .submit = .{ .ctx = undefined, .func = undefined },
        .path = undefined,
        .listener = undefined,
        .slots = &slots,
    };
    defer server.verified_sessions.deinit(testing.allocator);
    const listener_id = nextWebIdentity(ListenerId).?;
    server.setListenerId(listener_id);

    const caller: Bus.Caller = .{ .terminal = 42 };
    const first = nextWebIdentity(ConnectionId).?;
    const second = nextWebIdentity(ConnectionId).?;
    slots[0] = .{ .caller = caller, .round = 1, .connection_id = first };
    slots[1] = .{ .caller = caller, .round = 1, .connection_id = second };
    const epoch = (try server.registerVerifiedSession(listener_id, 42, null)).?;
    try testing.expect(server.bindVerifiedConnection(listener_id, first, 42, epoch));

    var queued: Pending = .{
        .alloc = testing.allocator,
        .arena = .init(testing.allocator),
        .caller = caller,
        .request = .web_diagnose,
    };
    defer queued.arena.deinit();
    server.beginWebRead(1, &queued);
    try testing.expectEqual(@as(?u64, null), queued.web_session_generation);
    server.beginWebRead(0, &queued);
    try testing.expectEqual(@as(?u64, @intFromEnum(epoch)), queued.web_session_generation);
    try server.endWebRead(0, &queued);

    server.releaseSlot(0);
    const reused = nextWebIdentity(ConnectionId).?;
    slots[0] = .{ .caller = caller, .round = 1, .connection_id = reused };
    try testing.expect(!server.bindVerifiedConnection(listener_id, first, 42, epoch));
    try testing.expectEqual(@as(?SessionEpoch, null), slots[0].session_epoch);
    try testing.expect(server.bindVerifiedConnection(listener_id, reused, 42, epoch));
}

test "3928: rotation cancels queued reads and rejects stale verification callbacks" {
    var slots: [3]Slot = @splat(.{});
    var server: Server = .{
        .alloc = testing.allocator,
        .io = testing.io,
        .submit = .{ .ctx = undefined, .func = undefined },
        .path = undefined,
        .listener = undefined,
        .slots = &slots,
    };
    defer server.verified_sessions.deinit(testing.allocator);
    const listener_id = nextWebIdentity(ListenerId).?;
    server.setListenerId(listener_id);

    const caller: Bus.Caller = .{ .terminal = 42 };
    const old_flow = nextWebIdentity(ConnectionId).?;
    const new_flow = nextWebIdentity(ConnectionId).?;
    const completed_flow = nextWebIdentity(ConnectionId).?;
    slots[0] = .{ .caller = caller, .connection_id = old_flow };
    slots[1] = .{ .caller = caller, .connection_id = new_flow };
    slots[2] = .{ .caller = caller, .connection_id = completed_flow };
    const old_epoch = (try server.registerVerifiedSession(listener_id, 42, null)).?;
    try testing.expect(server.bindVerifiedConnection(listener_id, old_flow, 42, old_epoch));
    var queued: Pending = .{
        .alloc = testing.allocator,
        .arena = .init(testing.allocator),
        .caller = caller,
        .request = .web_status,
    };
    defer queued.arena.deinit();
    server.beginWebRead(0, &queued);
    try testing.expect(server.bindVerifiedConnection(listener_id, completed_flow, 42, old_epoch));
    var completed: Pending = .{
        .alloc = testing.allocator,
        .arena = .init(testing.allocator),
        .caller = caller,
        .request = .web_diagnose,
    };
    defer completed.arena.deinit();
    server.beginWebRead(2, &completed);
    const old_result: wire.Response = .{ .json = "{\"status\":\"active\",\"count\":17}" };
    completed.complete(testing.io, old_result);

    const new_epoch = (try server.registerVerifiedSession(listener_id, 42, old_epoch)).?;
    try testing.expect(queued.settled.load(.acquire));
    try testing.expectEqualStrings(web_session_unauthorized.json, queued.response.?.json);
    const queued_response = server.webResponseForSend(0, &queued);
    try server.endWebRead(0, &queued);
    try testing.expectEqualStrings(web_session_unauthorized.json, queued_response.?.json);

    const completed_response = server.webResponseForSend(2, &completed);
    try server.endWebRead(2, &completed);
    try testing.expectEqualStrings(old_result.json, completed.response.?.json);
    try testing.expectEqualStrings(web_session_unauthorized.json, completed_response.?.json);
    try testing.expect(!server.bindVerifiedConnection(listener_id, old_flow, 42, new_epoch));
    try testing.expect(!server.bindVerifiedConnection(listener_id, new_flow, 42, old_epoch));
    try testing.expect(server.bindVerifiedConnection(listener_id, new_flow, 42, new_epoch));

    try testing.expect(server.invalidateVerifiedSession(listener_id, 42, old_epoch) == null);
    try testing.expect(server.bindVerifiedConnection(listener_id, new_flow, 42, new_epoch));
    const cursor = server.invalidateVerifiedSession(listener_id, 42, new_epoch).?;
    try testing.expect(!server.bindVerifiedConnection(listener_id, new_flow, 42, new_epoch));
    try testing.expect((try server.registerVerifiedSession(listener_id, 42, null)) == null);
    try testing.expect((try server.registerVerifiedSession(listener_id, 42, old_epoch)) == null);
    try testing.expect((try server.registerVerifiedSession(listener_id, 42, new_epoch)) == null);
    try testing.expect((try server.registerVerifiedSession(listener_id, 42, cursor)) != null);
}

test "3928: a retired connection still owns its slot until the reaper joins it" {
    var slots: [1]Slot = @splat(.{});
    var server: Server = .{
        .alloc = testing.allocator,
        .io = testing.io,
        .submit = .{ .ctx = undefined, .func = undefined },
        .path = undefined,
        .listener = undefined,
        .slots = &slots,
    };
    // No I/O is done. The stream is only a marker to exercise claimSlot.
    try testing.expectEqual(@as(?usize, 0), server.claimSlot(undefined));
    slots[0].stream = null;
    slots[0].thread = try std.Thread.spawn(.{}, struct {
        fn run() void {}
    }.run, .{});
    defer {
        slots[0].finished.store(true, .release);
        server.reapFinished();
    }
    // Drive the retiring thread's publication explicitly. It may have
    // returned already, but the reaper cannot reclaim it until it sees it.
    try testing.expectEqual(@as(?usize, null), server.claimSlot(undefined));
    server.reapFinished();
    try testing.expectEqual(@as(?usize, null), server.claimSlot(undefined));
    slots[0].finished.store(true, .release);
    try testing.expectEqual(@as(?usize, null), server.claimSlot(undefined));
    server.reapFinished();
    try testing.expectEqual(@as(?usize, 0), server.claimSlot(undefined));
}

test "3928: a first verifier registration cannot cross a listener restart" {
    var server: Server = .{
        .alloc = testing.allocator,
        .io = testing.io,
        .submit = .{ .ctx = undefined, .func = undefined },
        .path = undefined,
        .listener = undefined,
        .slots = &.{},
    };
    defer server.verified_sessions.deinit(testing.allocator);
    const old_listener = nextWebIdentity(ListenerId).?;
    server.setListenerId(old_listener);
    server.setListenerId(null);
    const new_listener = nextWebIdentity(ListenerId).?;
    server.setListenerId(new_listener);

    try testing.expect((try server.registerVerifiedSession(old_listener, 42, null)) == null);
    try testing.expect((try server.registerVerifiedSession(new_listener, 42, null)) != null);
}

test "3928: verified host ticket gate erases expired and revoked replies on the original flow" {
    if (comptime !bounded_web_write) return error.SkipZigTest;
    const Mailbox = VerifiedWebHostMailbox;
    const Fixture = struct {
        fn init(fd: c_int) !*Mailbox {
            return Mailbox.createVerified(@enumFromInt(1), fd, Mailbox.clockMs() + 30_000, null);
        }

        fn scopeFor(mailbox: *Mailbox) Pairing.Scope {
            return .{
                .host = .{
                    .instance = @intFromEnum(mailbox.listener_id),
                    .connection = @intFromEnum(mailbox.connection_id),
                },
                .binding = .{ .page = .{ .generation = 1, .document = 1 }, .lease = 1 },
            };
        }
    };
    var pairs: [3][2]std.c.fd_t = undefined;
    var opened: usize = 0;
    defer for (pairs[0..opened]) |pair| {
        _ = std.c.close(pair[0]);
        _ = std.c.close(pair[1]);
    };
    for (&pairs) |*pair| {
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, pair));
        opened += 1;
    }
    const ticket: Pairing.Ticket = @splat(0xab);
    const wiped: Pairing.Ticket = @splat(0);
    const old = try Fixture.init(pairs[0][0]);
    defer old.release();
    const old_scope = Fixture.scopeFor(old);
    try testing.expect(Mailbox.claim(old, old_scope, "doc", old.approval_deadline_ms));
    defer Mailbox.cancel(old, old_scope);
    try testing.expect(Mailbox.enqueue(old, old_scope, ticket, old.approval_deadline_ms));
    Mailbox.cancel(old, old_scope);
    try testing.expectEqual(@as(u8, 1), old.refs.load(.acquire));
    try testing.expectEqualSlices(u8, &wiped, &old.reply.ticket);
    try testing.expectError(error.WebWriteCancelled, old.sendOpenReply());

    const expired = try Fixture.init(pairs[1][0]);
    defer expired.release();
    const expired_scope = Fixture.scopeFor(expired);
    try testing.expect(Mailbox.claim(expired, expired_scope, "doc", expired.approval_deadline_ms));
    defer Mailbox.cancel(expired, expired_scope);
    const send_before = expired.approval_deadline_ms - 1;
    try testing.expect(Mailbox.enqueue(expired, expired_scope, ticket, send_before));
    {
        expired.mutex.lockUncancelable(Mailbox.gate_io.io());
        defer expired.mutex.unlock(Mailbox.gate_io.io());
        try testing.expect(expired.takeForSendLocked(send_before, true) == null);
    }
    try testing.expectEqualSlices(u8, &wiped, &expired.reply.ticket);
    try testing.expectError(error.WebWriteCancelled, expired.sendOpenReply());

    const current = try Fixture.init(pairs[2][0]);
    defer current.release();
    const current_scope = Fixture.scopeFor(current);
    try testing.expect(current.connection_id != old.connection_id);
    try testing.expect(Mailbox.claim(current, current_scope, "doc", current.approval_deadline_ms));
    defer Mailbox.cancel(current, current_scope);
    try testing.expect(Mailbox.enqueue(current, current_scope, ticket, current.approval_deadline_ms));
    Mailbox.cancel(old, old_scope);
    Mailbox.cancel(current, old_scope);
    try testing.expectEqual(@as(u8, 2), current.refs.load(.acquire));
    try current.sendOpenReply();

    const expected = "{\"ok\":true,\"ticket\":\"abababababababababababababababababababababababababababababababab\"}\n";
    const read_mode = try enterWebWriteMode(pairs[2][1]);
    defer restoreWebWriteMode(pairs[2][1], read_mode) catch {};
    var received: [expected.len]u8 = undefined;
    const n = std.c.recv(pairs[2][1], &received, received.len, std.c.MSG.DONTWAIT);
    try testing.expectEqual(@as(isize, expected.len), n);
    try testing.expectEqualStrings(expected, &received);

    // The frame owner times out independently of App dispatch. The
    // original stream is retired even if EOF cannot enter the queue.
    const timed_out = current.reserveCommand(.{ .redeem = ticket }).?;
    defer timed_out.release(); // worker reference
    defer timed_out.release(); // undispatched event reference
    timed_out.deadline_ms = Mailbox.clockMs();
    try testing.expectError(error.WebWriteTimeout, current.sendCommandAck(timed_out));
    try testing.expect(!Mailbox.live(current));
}

test "3928: authenticated flow ends pair once with successful registration by original connection ID" {
    const Fixture = struct {
        server_ref: *Server,
        refused_id: ConnectionId,
        rotate_during: ConnectionId,
        next_listener: ListenerId,
        ends: [4]AuthenticatedFlowEnd = undefined,
        count: usize = 0,
        ready_count: usize = 0,
        callbacks_outside_lock: bool = true,

        fn mainSubmit(_: *anyopaque, _: *Pending) void {}

        fn observe(ctx: *anyopaque, flow: AuthenticatedFlow) bool {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            if (flow.id == state.rotate_during) state.server_ref.setListenerId(state.next_listener);
            return flow.id != state.refused_id;
        }

        fn ready(ctx: *anyopaque, flow: AuthenticatedFlow) void {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            state.ready_count += 1;
            if (!state.server_ref.observedConnectionLive(flow.listener_id, flow.id, flow.terminal_id, false))
                state.callbacks_outside_lock = false;
        }

        fn notify(ctx: *anyopaque, event: AuthenticatedFlowEnd) void {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            if (state.server_ref.slots_mutex.tryLock()) {
                state.server_ref.slots_mutex.unlock(state.server_ref.io);
            } else state.callbacks_outside_lock = false;
            if (state.count < state.ends.len) state.ends[state.count] = event;
            state.count += 1;
        }

        fn simulateEof(server: *Server, index: usize) void {
            server.slots_mutex.lockUncancelable(server.io);
            const ended = FlowObservation.end(&server.slots[index], .connection_closed);
            server.slots_mutex.unlock(server.io);
            if (ended) |event| server.submit.callAuthenticatedFlowEnd(event);
        }
    };
    const listener_id = nextWebIdentity(ListenerId).?;
    const terminal_id: Bus.Id = 42;
    var slots: [5]Slot = @splat(.{});
    for (&slots) |*slot| {
        slot.connection_id = nextWebIdentity(ConnectionId).?;
        slot.caller = .{ .terminal = terminal_id };
    }
    var server: Server = .{
        .alloc = testing.allocator,
        .io = testing.io,
        .submit = .{
            .ctx = undefined,
            .func = Fixture.mainSubmit,
            .authenticated_flow = Fixture.observe,
            .authenticated_flow_ready = Fixture.ready,
            .authenticated_flow_end = Fixture.notify,
        },
        .path = undefined,
        .listener = undefined,
        .slots = &slots,
        .listener_id = listener_id,
    };
    defer server.verified_sessions.deinit(testing.allocator);
    var fixture: Fixture = .{
        .server_ref = &server,
        .refused_id = slots[1].connection_id.?,
        .rotate_during = slots[4].connection_id.?,
        .next_listener = nextWebIdentity(ListenerId).?,
    };
    server.submit.ctx = &fixture;
    for (slots[0..4], 0..) |slot, index| {
        server.observeAuthenticatedFlow(index, .{
            .listener_id = listener_id,
            .id = slot.connection_id.?,
            .terminal_id = terminal_id,
            .peer = null,
        });
    }
    const epoch = (try server.registerVerifiedSession(listener_id, terminal_id, null)).?;
    try testing.expect(server.bindVerifiedConnection(listener_id, slots[0].connection_id.?, terminal_id, epoch));
    try testing.expect(server.bindVerifiedConnection(listener_id, slots[1].connection_id.?, terminal_id, epoch));
    try testing.expect(server.invalidateVerifiedSession(listener_id, terminal_id, epoch) != null);
    try testing.expectEqual(@as(usize, 1), fixture.count);
    Fixture.simulateEof(&server, 0); // revoke already won
    Fixture.simulateEof(&server, 1); // observation registration failed
    Fixture.simulateEof(&server, 2);
    try testing.expectEqual(@as(usize, 2), fixture.count);
    try testing.expect(slots[3].flow_observation != null); // same terminal, different flow

    // Retire the listener during the fifth flow's observation. Its end
    // must wait until observe returns true, then use the old listener ID.
    server.observeAuthenticatedFlow(4, .{
        .listener_id = listener_id,
        .id = slots[4].connection_id.?,
        .terminal_id = terminal_id,
        .peer = null,
    });
    for (0..slots.len) |index| Fixture.simulateEof(&server, index);
    try testing.expect(fixture.callbacks_outside_lock);
    try testing.expectEqual(@as(usize, 4), fixture.count);
    // No ready notification after refusal or retirement during registration.
    try testing.expectEqual(@as(usize, 3), fixture.ready_count);
    for ([_]usize{ 0, 2, 3, 4 }, [_]AuthenticatedFlowEnd.Reason{
        .session_invalidated, .connection_closed, .listener_retired, .listener_retired,
    }, fixture.ends) |index, reason, observed_end| {
        try testing.expectEqual(AuthenticatedFlowEnd{
            .listener_id = listener_id,
            .id = slots[index].connection_id.?,
            .terminal_id = terminal_id,
            .reason = reason,
        }, observed_end);
    }
}

test "3928: pre-handshake host routing requires proof on the same accepted FD and listener" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const Mailbox = VerifiedWebHostMailbox;
    const Fixture = struct {
        const Mode = enum { ordinary, reject, wrong_fd, wrong_listener, rotated, expired, verified, cancelled_job };

        mode: Mode,
        server_ref: ?*Server = null,
        accepted_fd: c_int,
        listener_id: ListenerId,
        checks: usize = 0,
        refs: usize = 0,
        opens: usize = 0,
        polls: usize = 0,
        finishes: usize = 0,

        fn retain(ctx: *anyopaque) void {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            state.refs += 1;
        }

        fn release(ctx: *anyopaque) void {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            state.refs -= 1;
        }

        fn lookup(_: *anyopaque, _: ListenerId, _: Bus.Id, _: []const u8) ?SessionEpoch {
            return null;
        }

        fn notify() callconv(.c) void {}

        fn begin(ctx: *anyopaque, _: AcceptedWebHost) WebHostVerifier.Start {
            return .{ .pending = .{ .context = ctx, .poll = pollJob, .finish = finishJob } };
        }

        fn pollJob(ctx: *anyopaque, _: AcceptedWebHost) ?WebHostVerifier.Result {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            state.polls += 1;
            state.server_ref.?.setListenerId(null);
            return null;
        }

        fn finishJob(ctx: *anyopaque) void {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            state.finishes += 1;
        }

        fn admit(ctx: *anyopaque, offered: AcceptedWebHost) WebHostAdmission {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            state.checks += 1;
            if (offered.fd != state.accepted_fd or offered.listener_id != state.listener_id or
                Mailbox.clockMs() >= offered.decision_deadline_ms) return .reject;
            switch (state.mode) {
                .ordinary => return .ordinary,
                .reject => return .reject,
                .cancelled_job => {
                    const verifier: WebHostVerifier = .{
                        .context = ctx,
                        .retain = retain,
                        .release = release,
                        .begin = begin,
                    };
                    return verifier.decide(offered);
                },
                else => {},
            }
            if (state.mode == .rotated) state.server_ref.?.setListenerId(@enumFromInt(2));
            retain(ctx);
            return .{ .verified = .{
                .role = .count,
                .listener_id = if (state.mode == .wrong_listener) @enumFromInt(2) else offered.listener_id,
                .fd = if (state.mode == .wrong_fd) -1 else offered.fd,
                .approval_deadline_ms = if (state.mode == .expired) 0 else Mailbox.clockMs() + 30_000,
                .hooks = .{ .context = ctx, .retain = retain, .release = release, .session_epoch = lookup, .notify_main = notify },
            } };
        }

        fn submit(ctx: *anyopaque, posted: VerifiedWebHostEvent) bool {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            if (posted == .open) {
                const doc = posted.open.document[0..posted.open.document_len];
                if (std.mem.eql(u8, doc, "doc-fixture")) state.opens += 1;
            }
            // No real CLI evidence or App consumer in this fixture.
            posted.reject();
            return false;
        }
    };

    const listener_id: ListenerId = @enumFromInt(1);
    for ([_]Fixture.Mode{ .ordinary, .reject, .wrong_fd, .wrong_listener, .rotated, .expired, .verified, .cancelled_job }) |mode| {
        var pair: [2]std.c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
        defer for (pair) |fd| {
            _ = std.c.close(fd);
        };
        _ = try enterWebWriteMode(pair[0]);
        _ = try enterWebWriteMode(pair[1]);
        var fixture: Fixture = .{ .mode = mode, .accepted_fd = pair[0], .listener_id = listener_id };
        var server: Server = .{
            .alloc = testing.allocator,
            .io = testing.io,
            .submit = .{ .ctx = &fixture, .func = undefined, .verified_web_host_event = Fixture.submit },
            .path = undefined,
            .listener = undefined,
            .slots = &.{},
            .listener_id = listener_id,
            .running = .init(true),
        };
        fixture.server_ref = &server;
        const frame: []const u8 = if (mode == .ordinary)
            "{\"method\":\"auth\",\"params\":{\"token\":\"fixture\"}}\n"
        else
            "{\"method\":\"web_host_open\",\"document\":\"doc-fixture\"}\n";
        try testing.expectEqual(@as(isize, @intCast(frame.len)), std.c.send(pair[1], frame.ptr, frame.len, web_send_flags));
        try testing.expect(!server.routeAcceptedWebHost(pair[0])); // production default, no provider
        try testing.expectEqual(@as(usize, 0), fixture.opens);

        server.submit.web_host_admission = Fixture.admit;
        try testing.expectEqual(mode != .ordinary, server.routeAcceptedWebHost(pair[0]));
        try testing.expectEqual(@as(usize, 1), fixture.checks);
        try testing.expectEqual(@as(usize, 0), fixture.refs);
        const expected_jobs: usize = if (mode == .cancelled_job) 1 else 0;
        try testing.expectEqual(expected_jobs, fixture.polls);
        try testing.expectEqual(expected_jobs, fixture.finishes);
        try testing.expectEqual(@as(usize, if (mode == .verified) 1 else 0), fixture.opens);
        try testing.expect(std.c.fcntl(pair[0], std.c.F.GETFD) >= 0); // still owned by the caller
        if (mode != .verified) {
            var next_byte: [1]u8 = undefined;
            try testing.expectEqual(@as(isize, 1), std.c.recv(pair[0], &next_byte, 1, std.c.MSG.PEEK | std.c.MSG.DONTWAIT));
            try testing.expectEqual(@as(u8, '{'), next_byte[0]);
        }
    }
}

test "3928: interrupted ticket and ACK peeks cannot retry after the absolute write deadline" {
    if (comptime !bounded_web_write) return error.SkipZigTest;
    const Mailbox = VerifiedWebHostMailbox;
    const Fixture = struct {
        timestamp: std.Io.Timestamp,
        probes: usize = 0,

        fn now(ctx: *anyopaque) std.Io.Timestamp {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            return state.timestamp;
        }

        fn interrupted(ctx: *anyopaque) Mailbox.PeekResult {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            state.probes += 1;
            // If the next retry reaches this probe, stop the test rather
            // than spin indefinitely on a broken deadline check.
            if (state.probes != 1) return .clear;
            state.timestamp = .{ .nanoseconds = std.math.maxInt(i96) };
            return .interrupted;
        }
    };
    const ticket: Pairing.Ticket = @splat(0xab);
    const ticket_frame = "{\"ok\":true,\"ticket\":\"abababababababababababababababababababababababababababababababab\"}\n";
    for ([_]bool{ false, true }) |ack| {
        var pair: [2]std.c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
        defer for (pair) |fd| {
            _ = std.c.close(fd);
        };
        const peer_mode = try enterWebWriteMode(pair[1]);
        defer restoreWebWriteMode(pair[1], peer_mode) catch {};
        const flow = try Mailbox.createVerified(@enumFromInt(1), pair[0], Mailbox.clockMs() + 30_000, null);
        defer flow.release();
        const scope: Pairing.Scope = .{
            .host = .{ .instance = @intFromEnum(flow.listener_id), .connection = @intFromEnum(flow.connection_id) },
            .binding = .{ .page = .{ .generation = 1, .document = 1 }, .lease = 1 },
        };
        try testing.expect(Mailbox.claim(flow, scope, "doc", flow.approval_deadline_ms));
        defer Mailbox.cancel(flow, scope);
        try testing.expect(Mailbox.enqueue(flow, scope, ticket, flow.approval_deadline_ms));

        var clock_fixture: Fixture = .{ .timestamp = .now(Mailbox.gate_io.io(), .awake) };
        const injection: Mailbox.TestReplyIo = .{ .ctx = &clock_fixture, .now = Fixture.now, .peek = Fixture.interrupted };
        if (ack) {
            try flow.sendOpenReply();
            var received: [ticket_frame.len]u8 = undefined;
            var offset: usize = 0;
            while (offset < received.len) {
                const n = std.c.recv(pair[1], received[offset..].ptr, received.len - offset, std.c.MSG.DONTWAIT);
                try testing.expect(n > 0);
                offset += @intCast(n);
            }
            try testing.expectEqualStrings(ticket_frame, &received);
            const command = flow.reserveCommand(.{ .redeem = ticket }).?;
            defer command.release(); // worker
            defer command.release(); // the fixture is the App consumer
            command.complete(true);
            flow.test_reply_io = injection;
            try testing.expectError(error.WebWriteTimeout, flow.sendCommandAck(command));
        } else {
            flow.test_reply_io = injection;
            try testing.expectError(error.WebWriteTimeout, flow.sendOpenReply());
        }
        try testing.expectEqual(@as(usize, 1), clock_fixture.probes);
        try testing.expect(!Mailbox.live(flow));
        var stray: [1]u8 = undefined;
        try testing.expectEqual(@as(isize, 0), std.c.recv(pair[1], &stray, stray.len, std.c.MSG.DONTWAIT));
    }
}

test "3928: verified host drops input observed while the previous ACK is outstanding" {
    if (comptime !bounded_web_write) return error.SkipZigTest;
    const Mailbox = VerifiedWebHostMailbox;
    const ticket: Pairing.Ticket = @splat(0xab);
    const initial_reply = "{\"ok\":true,\"ticket\":\"abababababababababababababababababababababababababababababababab\"}\n";
    const ack = "{\"ok\":true}\n";
    const Fixture = struct {
        peer: c_int,
        outstanding: ?*VerifiedWebHostCommand = null,
        dispatched: usize = 0,
        eof_count: usize = 0,
        early_sent: bool = false,

        fn submit(ctx: *anyopaque, queued: VerifiedWebHostEvent) bool {
            const state: *@This() = @ptrCast(@alignCast(ctx));
            switch (queued) {
                .open, .debug => {
                    queued.reject();
                    return false;
                },
                .command => |command| {
                    state.dispatched += 1;
                    if (command.operation == .redeem) {
                        command.complete(true);
                        command.release();
                    } else {
                        // The first publish has been delivered to App's
                        // stand-in queue. Inject the next frame at this
                        // interleave, before App signals command.done.
                        if (state.outstanding != null) {
                            queued.reject();
                            return false;
                        }
                        state.outstanding = command;
                        const next = "{\"method\":\"web_host_publish\",\"sequence\":2,\"count\":3}\n";
                        state.early_sent = std.c.send(state.peer, next.ptr, next.len, web_send_flags) == next.len;
                    }
                    return true;
                },
                .eof => |eof| {
                    state.eof_count += 1;
                    eof.flow.release();
                    return true;
                },
            }
        }

        fn keep(_: *anyopaque) void {}
        fn notify() callconv(.c) void {}
        fn epoch(_: *anyopaque, _: ListenerId, _: Bus.Id, _: []const u8) ?SessionEpoch {
            return null;
        }

        fn expectFrame(peer_fd: c_int, expected: []const u8) !void {
            var buffer: [96]u8 = undefined;
            var offset: usize = 0;
            while (offset < expected.len) {
                const received = std.c.recv(peer_fd, buffer[offset..expected.len].ptr, expected.len - offset, std.c.MSG.DONTWAIT);
                try testing.expect(received > 0);
                offset += @intCast(received);
            }
            try testing.expectEqualStrings(expected, buffer[0..offset]);
        }
    };

    var pair: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    const peer_mode = try enterWebWriteMode(pair[1]);
    defer restoreWebWriteMode(pair[1], peer_mode) catch {};
    var fixture: Fixture = .{ .peer = pair[1] };
    const listener_id: ListenerId = @enumFromInt(1);
    var server: Server = .{
        .alloc = testing.allocator,
        .io = testing.io,
        .submit = .{ .ctx = &fixture, .func = undefined, .verified_web_host_event = Fixture.submit },
        .path = undefined,
        .listener = undefined,
        .slots = &.{},
        .listener_id = listener_id,
        .running = .init(true),
    };
    const flow = try Mailbox.createVerified(listener_id, pair[0], Mailbox.clockMs() + 30_000, .{
        .context = &fixture,
        .retain = Fixture.keep,
        .release = Fixture.keep,
        .session_epoch = Fixture.epoch,
        .notify_main = Fixture.notify,
    });
    defer flow.release();
    defer if (fixture.outstanding) |command| command.release();
    _ = try enterWebWriteMode(flow.fd);
    const scope: Pairing.Scope = .{
        .host = .{ .instance = @intFromEnum(listener_id), .connection = @intFromEnum(flow.connection_id) },
        .binding = .{ .page = .{ .generation = 1, .document = 1 }, .lease = 1 },
    };
    try testing.expect(Mailbox.claim(flow, scope, "doc", flow.approval_deadline_ms));
    defer Mailbox.cancel(flow, scope);
    try testing.expect(Mailbox.enqueue(flow, scope, ticket, flow.approval_deadline_ms));
    try flow.sendOpenReply();
    try Fixture.expectFrame(pair[1], initial_reply);
    try testing.expect(try server.serveVerifiedWebHostOperation(flow, .{ .redeem = ticket }));
    try Fixture.expectFrame(pair[1], ack);

    const first = "{\"method\":\"web_host_publish\",\"sequence\":1,\"count\":2}\n";
    try testing.expectEqual(@as(isize, first.len), std.c.send(pair[1], first.ptr, first.len, web_send_flags));
    try testing.expectError(error.WebHostEarlyInput, server.serveVerifiedWebHostActive(flow));
    try testing.expect(fixture.early_sent);
    try testing.expectEqual(@as(usize, 2), fixture.dispatched); // redeem and first publish only
    try testing.expect(!fixture.outstanding.?.done.isSet());
    try testing.expectEqual(@as(usize, 1), fixture.eof_count);
    try testing.expect(!Mailbox.live(flow));
}

test "3928: verified host frame is bounded and rejects malformed or pipelined input" {
    const open = "{\"method\":\"web_host_open\",\"document\":\"document-1\"}";
    var fragmented: HostReadBuffer(web_host_body_limit) = .{};
    @memcpy(fragmented.bytes[0..12], open[0..12]);
    try testing.expect((try fragmented.commit(12)) == null);
    @memcpy(fragmented.bytes[12..open.len], open[12..]);
    fragmented.bytes[open.len] = '\n';
    const decoded = try parseWebHostFrame((try fragmented.commit(open.len - 12 + 1)).?);
    try testing.expectEqualStrings("document-1", decoded.open.bytes[0..decoded.open.len]);

    var pipelined: HostReadBuffer(web_host_body_limit) = .{};
    @memcpy(pipelined.bytes[0..open.len], open);
    pipelined.bytes[open.len] = '\n';
    pipelined.bytes[open.len + 1] = '{';
    try testing.expectError(error.InvalidWebHostFrame, pipelined.commit(open.len + 2));

    var limit: HostReadBuffer(web_host_body_limit) = .{ .bytes = @splat(' ') };
    try testing.expectError(error.InvalidWebHostFrame, limit.commit(limit.bytes.len));
    const ticket = "abababababababababababababababababababababababababababababababab";
    const redemption = try parseWebHostFrame("{\"method\":\"web_host_redeem\",\"ticket\":\"" ++ ticket ++ "\"}");
    try testing.expectEqual(@as(u8, 0xab), redemption.operation.redeem[31]);
    const counters = try parseWebHostFrame("{\"method\":\"web_host_publish\",\"sequence\":1,\"count\":18446744073709551615}");
    try testing.expectEqual(std.math.maxInt(u64), counters.operation.publish.count);
    const stopped = try parseWebHostFrame("{\"method\":\"web_host_stop\"}");
    try testing.expect(stopped.operation == .stop);
    for ([_][]const u8{
        "{\"method\":\"web_host_open\",\"document\":\"one\",\"document\":\"two\"}",
        "{\"method\":\"web_host_open\",\"document\":\"document/1\"}",
        "{\"method\":\"web_host_stop\",\"scope\":1}",
        "{\"method\":\"web_host_redeem\",\"ticket\":\"" ++ ticket[1..] ++ "\"}",
        "{\"method\":\"web_host_redeem\",\"ticket\":\"x" ++ ticket[1..] ++ "\"}",
        "{\"method\":\"web_host_publish\",\"sequence\":0,\"count\":1}",
        "{\"method\":\"web_host_publish\",\"sequence\":1,\"count\":1.0}",
        "{\"method\":\"web_host_publish\",\"sequence\":1,\"count\":18446744073709551616}",
    }) |bad| try testing.expectError(error.InvalidWebHostFrame, parseWebHostFrame(bad));
}

test "3928: verified host receiver rejects absent evidence and handles deadline and half-frame EOF" {
    if (comptime !bounded_web_write) return error.SkipZigTest;
    const Mailbox = VerifiedWebHostMailbox;
    const matching: ListenerId = @enumFromInt(1);
    var listener_fixture: Server = .{
        .alloc = testing.allocator,
        .io = testing.io,
        .submit = .{ .ctx = undefined, .func = undefined },
        .path = undefined,
        .listener = undefined,
        .slots = &.{},
        .listener_id = matching,
        .running = .init(true),
    };
    var pair: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    const flow = try Mailbox.createVerified(matching, pair[0], Mailbox.clockMs() + 30_000, null);
    defer flow.release();
    _ = try enterWebWriteMode(flow.fd);
    try testing.expectError(error.WebHostReadTimeout, listener_fixture.readVerifiedHostFrame(flow, Mailbox.clockMs()));

    listener_fixture.listener_id = @enumFromInt(2);
    try testing.expect((try listener_fixture.readVerifiedHostFrame(flow, null)) == null);
    listener_fixture.listener_id = matching;

    const peer_mode = try enterWebWriteMode(pair[1]);
    defer restoreWebWriteMode(pair[1], peer_mode) catch {};
    // Separate reads on the same socket preserve the next frame boundary.
    const first = "{\"method\":\"web_host_open\",\"document\":\"one\"}\n";
    const second = "{\"method\":\"web_host_stop\"}\n";
    try testing.expectEqual(@as(isize, first.len), std.c.send(pair[1], first.ptr, first.len, web_send_flags));
    const received_open = (try listener_fixture.readVerifiedHostFrame(flow, flow.approval_deadline_ms)).?;
    try testing.expectEqualStrings("one", received_open.open.bytes[0..received_open.open.len]);
    try testing.expectEqual(@as(isize, second.len), std.c.send(pair[1], second.ptr, second.len, web_send_flags));
    const received_stop = (try listener_fixture.readVerifiedHostFrame(flow, flow.approval_deadline_ms)).?;
    try testing.expect(received_stop.operation == .stop);

    const fragment = "{\"method\":";
    try testing.expectEqual(@as(isize, fragment.len), std.c.send(pair[1], fragment.ptr, fragment.len, web_send_flags));
    try testing.expectEqual(@as(c_int, 0), std.c.shutdown(pair[1], std.c.SHUT.WR));
    try testing.expectError(error.TruncatedWebHostFrame, listener_fixture.readVerifiedHostFrame(flow, flow.approval_deadline_ms));
    try testing.expectError(error.InvalidWebHostAdmission, listener_fixture.serveVerifiedWebHost(flow));
    try testing.expect(!Mailbox.live(flow));
}

test "3928: host ACK revoke wins before first send and before partial retry" {
    if (comptime !bounded_web_write) return error.SkipZigTest;
    const Mailbox = VerifiedWebHostMailbox;
    const ack = "{\"ok\":true}\n";
    const ticket: Pairing.Ticket = @splat(0xab);
    const open_frame = "{\"ok\":true,\"ticket\":\"abababababababababababababababababababababababababababababababab\"}\n";
    for ([_]bool{ false, true }) |partial| {
        var pair: [2]std.c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
        defer for (pair) |fd| {
            _ = std.c.close(fd);
        };
        const flow = try Mailbox.createVerified(@enumFromInt(1), pair[0], Mailbox.clockMs() + 30_000, null);
        defer flow.release();
        const scope: Pairing.Scope = .{
            .host = .{
                .instance = @intFromEnum(flow.listener_id),
                .connection = @intFromEnum(flow.connection_id),
            },
            .binding = .{ .page = .{ .generation = 1, .document = 1 }, .lease = 1 },
        };
        try testing.expect(Mailbox.claim(flow, scope, "doc", flow.approval_deadline_ms));
        defer Mailbox.cancel(flow, scope);
        try testing.expect(Mailbox.enqueue(flow, scope, ticket, flow.approval_deadline_ms));
        try flow.sendOpenReply();
        const read_mode = try enterWebWriteMode(pair[1]);
        defer restoreWebWriteMode(pair[1], read_mode) catch {};
        var open_bytes: [open_frame.len]u8 = undefined;
        var open_len: usize = 0;
        while (open_len < open_bytes.len) {
            const received = std.c.recv(pair[1], open_bytes[open_len..].ptr, open_bytes.len - open_len, std.c.MSG.DONTWAIT);
            try testing.expect(received > 0);
            open_len += @intCast(received);
        }
        try testing.expectEqualStrings(open_frame, &open_bytes);

        const cmd = flow.reserveCommand(.{ .redeem = ticket }).?;
        defer cmd.release(); // sender
        defer cmd.release(); // synthetic App event
        cmd.complete(true);
        const sender: Mailbox.AckSender = .{ .command = cmd };
        const deadline = Mailbox.absoluteDeadline(cmd.deadline_ms);
        const send_mode = try enterWebWriteMode(flow.fd);
        defer restoreWebWriteMode(flow.fd, send_mode) catch {};
        const already_sent: usize = if (partial) 5 else 0;
        if (partial) {
            const result = try sender.sendOnce(deadline, ack[0..already_sent]);
            try testing.expectEqual(WebSendResult{ .written = already_sent }, result);
        }

        // Win the gate before App teardown. The claim reference and
        // original socket are still live, so shutdown cannot mask a send.
        Mailbox.revokeSend(flow, scope);
        try testing.expect(flow.app_owned);
        try testing.expectError(error.WebWriteCancelled, sender.sendOnce(deadline, ack[already_sent..]));
        Mailbox.cancel(flow, scope);

        var received: [ack.len]u8 = undefined;
        var total: usize = 0;
        while (true) {
            const n = std.c.recv(pair[1], received[total..].ptr, received.len - total, std.c.MSG.DONTWAIT);
            try testing.expect(n >= 0);
            if (n == 0) break;
            total += @intCast(n);
            try testing.expect(total <= already_sent);
        }
        try testing.expectEqualStrings(ack[0..already_sent], received[0..total]);
    }
}

test "3928: host ticket revoke wins before first send and before partial-frame retry" {
    if (comptime !bounded_web_write) return error.SkipZigTest;
    const Mailbox = VerifiedWebHostMailbox;
    const frame = "{\"ok\":true,\"ticket\":\"abababababababababababababababababababababababababababababababab\"}\n";
    const ticket: Pairing.Ticket = @splat(0xab);
    for ([_]bool{ false, true }) |partial| {
        var pair: [2]std.c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
        defer for (pair) |fd| {
            _ = std.c.close(fd);
        };
        const mailbox = try Mailbox.createVerified(@enumFromInt(1), pair[0], Mailbox.clockMs() + 30_000, null);
        defer mailbox.release();
        const scope: Pairing.Scope = .{
            .host = .{
                .instance = @intFromEnum(mailbox.listener_id),
                .connection = @intFromEnum(mailbox.connection_id),
            },
            .binding = .{ .page = .{ .generation = 1, .document = 1 }, .lease = 1 },
        };
        try testing.expect(Mailbox.claim(mailbox, scope, "doc", mailbox.approval_deadline_ms));
        defer Mailbox.cancel(mailbox, scope);
        try testing.expect(Mailbox.enqueue(mailbox, scope, ticket, mailbox.approval_deadline_ms));
        var reply = mailbox.readyReply().?;
        defer std.crypto.secureZero(u8, &reply.ticket);
        const sender: Mailbox.ReplySender = .{ .mailbox = mailbox, .scope = reply.scope };
        const deadline = Mailbox.absoluteDeadline(reply.deadline_ms);
        const send_mode = try enterWebWriteMode(mailbox.fd);
        defer restoreWebWriteMode(mailbox.fd, send_mode) catch {};

        // Limit the first syscall to a proper prefix to reach the partial
        // frame boundary deterministically without relying on buffer size.
        const already_sent: usize = if (partial) 24 else 0;
        if (partial) {
            const wrote = try sender.sendOnce(deadline, frame[0..already_sent]);
            try testing.expectEqual(WebSendResult{ .written = already_sent }, wrote);
        }

        // Pause revocation after its gate transition but before shutdown.
        // This isolates the userspace arbitration from the kernel's EPIPE.
        mailbox.mutex.lockUncancelable(Mailbox.gate_io.io());
        mailbox.retireLocked();
        mailbox.mutex.unlock(Mailbox.gate_io.io());
        try testing.expectError(error.WebWriteCancelled, sender.sendOnce(deadline, frame[already_sent..]));
        mailbox.retire();

        const read_mode = try enterWebWriteMode(pair[1]);
        defer restoreWebWriteMode(pair[1], read_mode) catch {};
        var received: [frame.len]u8 = undefined;
        // shutdown has already run. Drain exactly the bytes committed before
        // revocation, followed by EOF, through the physical old peer.
        var total: usize = 0;
        while (true) {
            const n = std.c.recv(pair[1], received[total..].ptr, received.len - total, std.c.MSG.DONTWAIT);
            try testing.expect(n >= 0);
            if (n == 0) break;
            total += @intCast(n);
            try testing.expect(total <= already_sent);
        }
        try testing.expectEqualStrings(frame[0..already_sent], received[0..total]);
    }
}

fn fillWebTestSocket(fd: c_int, prefix: []const u8) !void {
    const previous = try enterWebWriteMode(fd);
    if (prefix.len != 0) {
        try testing.expectEqual(@as(isize, @intCast(prefix.len)), std.c.send(fd, prefix.ptr, prefix.len, web_send_flags));
    }
    const spaces: [4096]u8 = @splat(' ');
    // If a full chunk cannot fit, exhaust any remaining room a short
    // response could otherwise use before starting the deadline test.
    for ([_][]const u8{ &spaces, " " }) |chunk| {
        for (0..4096) |_| {
            const written = std.c.send(fd, chunk.ptr, chunk.len, web_send_flags);
            if (written > 0) continue;
            try testing.expect(std.c.errno(written) == .AGAIN);
            break;
        } else return error.TestSocketNeverBackpressured;
    }
    try restoreWebWriteMode(fd, previous);
}

test "3928: revoking a started Web write shuts down its backpressured socket only" {
    if (comptime !bounded_web_write) return error.SkipZigTest;
    const io = testing.io;
    var blocked_pair: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &blocked_pair));
    defer for (blocked_pair) |fd| {
        _ = std.c.close(fd);
    };
    var other_pair: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &other_pair));
    defer for (other_pair) |fd| {
        _ = std.c.close(fd);
    };

    var slots: [2]Slot = @splat(.{});
    var server: Server = .{
        .alloc = testing.allocator,
        .io = io,
        .submit = .{ .ctx = undefined, .func = undefined },
        .path = undefined,
        .listener = undefined,
        .slots = &slots,
    };
    defer server.verified_sessions.deinit(testing.allocator);
    const listener_id = nextWebIdentity(ListenerId).?;
    server.setListenerId(listener_id);
    const blocked_id = nextWebIdentity(ConnectionId).?;
    const other_id = nextWebIdentity(ConnectionId).?;
    const caller: Bus.Caller = .{ .terminal = 42 };
    slots[0] = .{ .occupied = true, .caller = caller, .connection_id = blocked_id };
    slots[1] = .{ .occupied = true, .caller = .{ .terminal = 43 }, .connection_id = other_id };
    const epoch = (try server.registerVerifiedSession(listener_id, 42, null)).?;
    const other_epoch = (try server.registerVerifiedSession(listener_id, 43, null)).?;
    try testing.expect(server.bindVerifiedConnection(listener_id, blocked_id, 42, epoch));
    try testing.expect(server.bindVerifiedConnection(listener_id, other_id, 43, other_epoch));

    const fd = std.c.fcntl(blocked_pair[0], std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
    try testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    var pending: Pending = .{
        .alloc = testing.allocator,
        .arena = .init(testing.allocator),
        .caller = caller,
        .request = .web_diagnose,
        .web_send_fd = fd,
    };
    defer pending.arena.deinit();
    server.beginWebRead(0, &pending);
    defer server.endWebRead(0, &pending) catch {};
    pending.complete(io, .{ .json = "{\"status\":\"active\",\"count\":17}" });
    try testing.expect(server.beginWebSend(0, &pending));

    // Advance the real socket to a partially written frame with a peer that
    // has read nothing, then exercise cancellation at this exact interleave.
    try fillWebTestSocket(blocked_pair[0], "{\"ok\":true,\"result\":");

    const began: std.Io.Timestamp = .now(io, .awake);
    try testing.expect(server.invalidateVerifiedSession(listener_id, 42, epoch) != null);
    try testing.expect(began.durationTo(.now(io, .awake)).toMilliseconds() < 2_000);

    // The still-open alias must be unwritable in the kernel, independently of
    // the userspace cancellation flag. Another connection remains writable.
    const tail = "17}\n";
    try testing.expect(std.c.send(blocked_pair[0], tail, tail.len, web_send_flags) < 0);
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(web_write_budget_ms),
    });
    try testing.expectError(error.WebWriteCancelled, writeWebBytes(io, blocked_pair[0], &pending.web_send_cancelled, deadline, tail));
    try testing.expectEqual(@as(isize, tail.len), std.c.send(other_pair[0], tail, tail.len, web_send_flags));
    var received: [tail.len]u8 = undefined;
    try testing.expectEqual(@as(isize, tail.len), std.c.recv(other_pair[1], &received, received.len, std.c.MSG.DONTWAIT));
    try testing.expectEqualStrings(tail, &received);
    try testing.expect(server.bindVerifiedConnection(listener_id, other_id, 43, other_epoch));
}

test "3928: Web writes restore socket flags and time out with a full unread peer" {
    if (comptime !bounded_web_write) return error.SkipZigTest;
    const io = testing.io;
    var sockets: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &sockets));
    defer for (sockets) |fd| {
        _ = std.c.close(fd);
    };
    const fd = sockets[0];
    const alias = std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
    try testing.expect(alias >= 0);
    defer _ = std.c.close(alias);
    const original_flags = std.c.fcntl(fd, std.c.F.GETFL);
    try testing.expect(original_flags >= 0);
    var pending: Pending = .{
        .alloc = testing.allocator,
        .arena = .init(testing.allocator),
        .caller = .{ .terminal = 42 },
        .request = .web_diagnose,
        .web_send_fd = alias,
    };
    defer pending.arena.deinit();

    const first_deadline: std.Io.Clock.Timestamp = .fromNow(io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(web_write_budget_ms),
    });
    try writeWebBytes(io, fd, &pending.web_send_cancelled, first_deadline, "first");
    try testing.expectEqual(original_flags, std.c.fcntl(fd, std.c.F.GETFL));
    try testing.expectEqual(original_flags, std.c.fcntl(alias, std.c.F.GETFL));

    try fillWebTestSocket(fd, "");
    try testing.expectEqual(original_flags, std.c.fcntl(fd, std.c.F.GETFL));
    const began: std.Io.Timestamp = .now(io, .awake);
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(web_write_budget_ms),
    });
    try testing.expectError(error.WebWriteTimeout, writeWebBytes(io, fd, &pending.web_send_cancelled, deadline, "unsent"));
    const elapsed = began.durationTo(.now(io, .awake)).toMilliseconds();
    try testing.expect(elapsed >= web_write_budget_ms and elapsed < 2_000);
    try testing.expect(std.c.send(alias, "late", 4, web_send_flags) < 0);
}

const WebReplyBoundaryFixture = struct {
    const Mode = enum { unsupported, cancel_before_finish, cancel_after_finish };

    mode: Mode,
    server: Server,
    ordinary_calls: std.atomic.Value(usize) = .init(0),
    web_calls: std.atomic.Value(usize) = .init(0),
    revoked: std.atomic.Value(bool) = .init(false),

    // Set and consumed on the same connection thread.
    observed: ?AuthenticatedFlow = null,
    epoch: ?SessionEpoch = null,

    fn init(self: *WebReplyBoundaryFixture, mode: Mode) !void {
        const io = testing.io;
        const alloc = testing.allocator;
        const path = try defaultPath(alloc, io, "/tmp");
        defer alloc.free(path);
        self.* = .{
            .mode = mode,
            .server = try Server.init(alloc, io, path, .{
                .ctx = self,
                .func = submit,
                .authenticated_flow = observe,
            }, 2),
        };
        errdefer self.server.deinit();
        self.server.web_write_supported = mode != .unsupported;
        if (mode == .cancel_before_finish) self.server.after_web_write = revoke;
        try self.server.start();
    }

    fn observe(ctx: *anyopaque, flow: AuthenticatedFlow) bool {
        const self: *WebReplyBoundaryFixture = @ptrCast(@alignCast(ctx));
        if (self.mode == .unsupported) return false;
        const epoch = (self.server.registerVerifiedSession(flow.listener_id, flow.terminal_id, null) catch return false) orelse return false;
        if (!self.server.bindVerifiedConnection(flow.listener_id, flow.id, flow.terminal_id, epoch)) return false;
        self.observed = flow;
        self.epoch = epoch;
        return true;
    }

    fn submit(ctx: *anyopaque, pending: *Pending) void {
        const self: *WebReplyBoundaryFixture = @ptrCast(@alignCast(ctx));
        defer pending.release();
        switch (pending.request) {
            .web_status, .web_diagnose => {
                _ = self.web_calls.fetchAdd(1, .release);
                pending.complete(self.server.io, if (pending.web_session_generation != null)
                    .{ .json = "{\"status\":\"active\",\"count\":17}" }
                else
                    web_session_unauthorized);
            },
            else => {
                _ = self.ordinary_calls.fetchAdd(1, .release);
                if (self.mode == .cancel_after_finish) revoke(ctx);
                pending.complete(self.server.io, .ok);
            },
        }
    }

    fn revoke(ctx: *anyopaque) void {
        const self: *WebReplyBoundaryFixture = @ptrCast(@alignCast(ctx));
        const flow = self.observed orelse return;
        const epoch = self.epoch orelse return;
        if (self.server.invalidateVerifiedSession(flow.listener_id, flow.terminal_id, epoch) != null)
            self.revoked.store(true, .release);
    }

    fn connectAuthenticated(self: *WebReplyBoundaryFixture) !transport.Conn {
        const io = self.server.io;
        const token = try self.server.issueToken(42);
        const stream = try connect(io, self.server.path);
        errdefer stream.close(io);
        var write_buf: [256]u8 = undefined;
        var writer = stream.writer(io, &write_buf);
        try writer.interface.print("{{\"method\":\"auth\",\"params\":{{\"token\":\"{s}\"}}}}\n", .{token});
        try writer.interface.flush();
        var read_buf: [128]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        const reply = (try reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream;
        try testing.expectEqualStrings("{\"ok\":true}", reply);
        return stream;
    }
};

test "3928: unsupported Web reads do not dispatch or close the same MCP connection" {
    if (!transport.available) return error.SkipZigTest;
    var fixture: WebReplyBoundaryFixture = undefined;
    try fixture.init(.unsupported);
    defer fixture.server.deinit();
    const io = fixture.server.io;
    const stream = try fixture.connectAuthenticated();
    defer stream.close(io);
    var write_buf: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("{\"method\":\"web_status\"}\n{\"method\":\"web_diagnose\"}\n{\"method\":\"me\"}\n");
    try writer.interface.flush();

    var read_buf: [512]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    for (0..2) |_| {
        const denied = (try reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream;
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, denied, .{});
        defer parsed.deinit();
        try testing.expect(!parsed.value.object.get("ok").?.bool);
        try testing.expectEqualStrings("WebDebuggerUnsupported", parsed.value.object.get("code").?.string);
    }
    try testing.expectEqualStrings("{\"ok\":true}", (try reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream);
    try testing.expectEqual(@as(usize, 0), fixture.web_calls.load(.acquire));
    try testing.expectEqual(@as(usize, 1), fixture.ordinary_calls.load(.acquire));
}

test "3928: final Web send and revocation decide whether a pipelined MCP call dispatches" {
    if (comptime !bounded_web_write) return error.SkipZigTest;
    for ([_]WebReplyBoundaryFixture.Mode{ .cancel_before_finish, .cancel_after_finish }) |mode| {
        var fixture: WebReplyBoundaryFixture = undefined;
        try fixture.init(mode);
        defer fixture.server.deinit();
        const io = fixture.server.io;
        const stream = try fixture.connectAuthenticated();
        defer stream.close(io);
        var write_buf: [256]u8 = undefined;
        var writer = stream.writer(io, &write_buf);
        try writer.interface.writeAll("{\"method\":\"web_diagnose\"}\n{\"method\":\"me\"}\n");
        try writer.interface.flush();

        var read_buf: [512]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        if (mode == .cancel_before_finish) {
            // A full Web frame may already have reached the peer, or socket
            // shutdown may discard it. No ordinary response may follow.
            while (reader.interface.takeDelimiter('\n') catch null) |line| {
                try testing.expectEqualStrings("{\"ok\":true,\"result\":{\"status\":\"active\",\"count\":17}}", line);
            }
            try testing.expectEqual(@as(usize, 0), fixture.ordinary_calls.load(.acquire));
        } else {
            const count = (try reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream;
            try testing.expectEqualStrings("{\"ok\":true,\"result\":{\"status\":\"active\",\"count\":17}}", count);
            const ordinary = (try reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream;
            try testing.expectEqualStrings("{\"ok\":true}", ordinary);
            try testing.expectEqual(@as(usize, 1), fixture.ordinary_calls.load(.acquire));
        }
        try testing.expect(fixture.revoked.load(.acquire));
        try testing.expectEqual(@as(usize, 1), fixture.web_calls.load(.acquire));
    }
}

test "3928: a marked-ended managed session cannot bind or read before retirement" {
    const Gate = struct {
        live: bool = true,

        fn allows(ctx: *anyopaque, _: ListenerId, _: Bus.Id, _: SessionEpoch) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.live;
        }
    };
    var gate: Gate = .{};
    var slots: [2]Slot = @splat(.{});
    var server: Server = .{
        .alloc = testing.allocator,
        .io = testing.io,
        .submit = .{ .ctx = undefined, .func = undefined, .verified_session_gate = .{
            .ctx = &gate,
            .live = Gate.allows,
        } },
        .path = undefined,
        .listener = undefined,
        .slots = &slots,
    };
    defer server.verified_sessions.deinit(testing.allocator);
    const listener_id = nextWebIdentity(ListenerId).?;
    server.setListenerId(listener_id);
    const caller: Bus.Caller = .{ .terminal = 42 };
    const first = nextWebIdentity(ConnectionId).?;
    const second = nextWebIdentity(ConnectionId).?;
    slots[0] = .{ .caller = caller, .connection_id = first };
    slots[1] = .{ .caller = caller, .connection_id = second };
    const epoch = (try server.registerVerifiedSession(listener_id, 42, null)).?;
    try testing.expect(server.bindVerifiedConnection(listener_id, first, 42, epoch));
    var queued: Pending = .{
        .alloc = testing.allocator,
        .arena = .init(testing.allocator),
        .caller = caller,
        .request = .web_diagnose,
    };
    defer queued.arena.deinit();
    server.beginWebRead(0, &queued);
    try testing.expect(queued.web_session_generation != null);
    try testing.expect(queued.webSessionStillLive());

    gate.live = false;
    try testing.expect(!server.bindVerifiedConnection(listener_id, second, 42, epoch));
    try testing.expect(!queued.webSessionStillLive());
    try server.endWebRead(0, &queued);
    queued.web_session_generation = null;
    queued.web_read_gate = null;
    server.beginWebRead(0, &queued);
    try testing.expect(queued.web_session_generation == null);
}
