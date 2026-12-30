//! What an agent CLI says about itself, in words that belong to no CLI.
//!
//! Each CLI's hooks have their own names and their own payloads. `polter
//! +hook --cli <name> <event>` reads one of those payloads and turns it into
//! an `Event` here; everything past that point -- the RPC, the bus, the
//! notices -- knows only this vocabulary. See
//! `dev-docs/poltergeist/adapters.md`, sections 3.3 and 3.4.
//!
//! Pure: bytes in, values out. The translation tables are the part that
//! has to follow somebody else's interface, so they are the part that is
//! tested against payloads of the shape that interface documents.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    /// Not a hook: `+launch` saying it has just configured hooks into the
    /// CLI it is about to start, so silence from here on means something.
    /// See `Bus.Hooks`.
    hooks_expected,
    /// Not a hook either: `+launch` saying the CLI it was to start did not
    /// start, so nothing it said before stands -- no hooks are coming, and
    /// no agent will connect from this terminal on this launch's account.
    /// `detail` is which kind of failure (`LaunchFailure`).
    launch_failed,
    /// Not a hook either: `+launch --group=<name>` saying the agent it is
    /// about to start is for that group (task 1844). `detail` is the
    /// group's name. Moves nothing on the bus and shows no agent: the host
    /// keeps it, and once the agent here is heard decides whether it goes
    /// in the group (`App.launchJoin`) -- only when the group's supervisor
    /// is the one that launched it.
    launched_for_group,
    /// Not a hook either: `+launch --launcher=<key>` saying the agent it is
    /// about to start goes through a launcher of the person's own (task
    /// 2156, `Launchers`). `detail` is the launcher's key, `cli` the CLI
    /// underneath. Moves nothing on the bus: the host keeps it by terminal,
    /// for `terminal_list`, the session record and the line a supervisor
    /// types to bring the agent back.
    launched_with,
    /// Not a hook either: `+launch` saying whether supervisor auto-approval
    /// actually took effect for this launch (`detail`: `"on"` / `"off"`), so
    /// runtime approval scheduling never re-reads the role library or overrides
    /// an opaque launcher, worker, seat, or explicit restricted policy.
    launched_auto_approve,
    session_started,
    turn_started,
    turn_ended,
    turn_failed,
    /// An API error the CLI is trying again after, without ending the turn:
    /// opencode's `session.retry.scheduled` (tasks 1777, 1806). **Not `turn_failed`**
    /// -- the turn has not ended and may yet finish -- and not `in_turn`
    /// either: the one thing it is doing is waiting on the provider, which
    /// can go on without end, behind a screen that never stops moving
    /// (#734). `detail` is the CLI's word for the error, `note` the attempt.
    turn_retrying,
    awaiting_approval,
    awaiting_input,
    /// A tool call finished: the agent is working, whatever it was waiting
    /// on before. Claude Code's `PostToolUse`, which fires after every
    /// tool call -- and so is the one hook that says a turn went on after
    /// an approval or an answer; the next one otherwise is that turn's
    /// `Stop` (task 1561). **Not `turn_started`**: that one says a turn
    /// began, from any state, and drops what was waiting about the last
    /// one; this one is said a hundred times inside one turn and moves
    /// only a terminal that was waiting (`Bus.agentEvent`).
    turn_resumed,
    /// A tool call is starting: Claude Code's `PreToolUse` (task 1625).
    /// Paired with the `turn_resumed` its `PostToolUse` or
    /// `PostToolUseFailure` says when it ends, so the bus can tell a turn
    /// that is running a long command from a turn with nothing running in
    /// it -- the two read the same on the `no tool call` clock (#62).
    /// Moves nothing else: not the state, not the clocks, not the box.
    tool_started,
    /// Not a hook either: `polter +statusline` saying it has just written
    /// the allowance it was handed (`QuotaWatch`). It says nothing about
    /// what the agent is doing and changes nothing the bus keeps -- it is
    /// here because it comes from the same place by the same road, and a
    /// request of its own would be that road built twice.
    allowance_written,
    /// Not a hook either: `polter +statusline` saying how full the
    /// session's context window is, as the CLI's status line input said it
    /// (`context_used`, task 1779). Like `allowance_written` it says nothing
    /// about what the agent is doing: it moves no state, no clock and
    /// nothing in the box, and only the reading kept beside the agent
    /// (`Bus.Agent.context`).
    context_reported,
};

/// The `detail` of a `hooks_expected` whose CLI says nothing until its first
/// turn (`agent_cli.HooksHeard.first_turn`), or null for one that speaks
/// when it starts.
pub fn hooksExpectedDetail(at_first_turn: bool) ?[]const u8 {
    return if (at_first_turn) first_turn else null;
}

/// Whether a `hooks_expected` said its CLI's first hook comes with its
/// first turn. Any other word, or none, is the wait from the launch.
pub fn heardAtFirstTurn(detail: ?[]const u8) bool {
    const d = detail orelse return false;
    return std.mem.eql(u8, d, first_turn) or std.mem.eql(u8, d, first_prompt);
}

/// Whether a `hooks_expected` said Polter is to type the first prompt
/// (`agent_cli.HooksHeard.first_prompt`, task 1746). Its first hook comes
/// with that turn as well (`heardAtFirstTurn`).
pub fn firstPromptOwed(detail: ?[]const u8) bool {
    const d = detail orelse return false;
    return std.mem.eql(u8, d, first_prompt);
}

const first_turn = "first_turn";
/// The `detail` of a `hooks_expected` whose first prompt Polter types.
pub const first_prompt = "first_prompt";

/// Why a launch started no CLI, as `+launch` says it in `detail`.
pub const LaunchFailure = enum {
    /// The CLI's program is not there to run: not installed, or not on the
    /// path this terminal has.
    not_found,
    /// Anything else that stopped it before the CLI ran: no adapter for
    /// it, the adapter gave no command, the role is not there, the program
    /// is there and could not be run.
    failed,
    /// The CLI started and was gone again at once, with a failing code
    /// (`exitedAtOnce`; task 1712): Codex 0.154 handed a flag it does not
    /// take prints one line and exits 2. Said by `+launch` where it waits
    /// for the CLI (Windows); `note` has the code and how long it ran. The
    /// bus takes it as a failed launch only while no agent has connected
    /// since the launch (`Bus.launchExitIsFailure`) -- an agent that did
    /// connect and then quit is an agent that left.
    exited,
    /// Nothing connected from the terminal within `Bus.launch_agent_wait_ms`
    /// of the launch (task 1712). Said by the app, not by `+launch`: on
    /// POSIX `+launch` becomes the CLI and is not there to see it exit, so
    /// this is the one report that covers every way a launch can come to
    /// nothing.
    no_agent,

    /// What `detail` says; `failed` for a word this build does not know,
    /// so that a newer `+launch` is still heard as a failure.
    pub fn parse(detail: ?[]const u8) LaunchFailure {
        const d = detail orelse return .failed;
        return std.meta.stringToEnum(LaunchFailure, d) orelse .failed;
    }
};

/// How soon a CLI that `+launch` started may exit, with a failing code,
/// and have that read as the launch failing rather than as the CLI's own
/// end (task 1712). A refused flag or a missing sign-in exits in well under
/// a second; fifteen leaves room for a cold Windows machine and stays far
/// short of a session anybody used.
pub const exited_at_once_ms: u64 = 15 * std.time.ms_per_s;

/// Whether a CLI that exited with `code` after `ran_ms` came to nothing
/// (`LaunchFailure.exited`). A code of zero is the CLI's own choice --
/// `/exit` before a first turn, a `--version` -- and is never one.
pub fn exitedAtOnce(code: u8, ran_ms: u64) bool {
    return code != 0 and ran_ms < exited_at_once_ms;
}

/// The most of a final answer that is carried. `terminal_turn` hands out
/// no more than this, and the request that carries it has to fit under
/// `Server.max_request_bytes` even after JSON escaping has doubled it.
pub const max_text_bytes = 16 * 1024;

/// How much of a command goes into an approval's one-line summary.
pub const summary_chars = 120;

/// The most of a tool call's input that is carried while it waits for
/// approval (task 1651). Less than `max_text_bytes` would allow alone,
/// because an approval carries both: its command in `text` for the
/// control room, and the whole input here for a supervisor deciding.
/// `+hook` cuts this further if the request would not fit
/// (`hook.fitRequest`); `input_bytes` still says how long it was.
pub const max_input_bytes = 24 * 1024;

/// One thing an agent CLI said about itself.
///
/// **No defaults, on purpose.** Every translation has to say what it put in
/// every field, so a table row that forgot one is a compile error naming
/// it rather than a field that silently reads as absent. The field names
/// are the RPC's parameter names (`wire.rejectUnknownParams` reads them).
pub const Event = struct {
    event: Kind,

    /// Which CLI said it: the `--cli` given to `+hook`.
    cli: []const u8,

    session_id: ?[]const u8,

    /// Which of the session's agents said it, when it was not the main one:
    /// Claude Code's `agent_id`, present only inside a subagent (task 1561).
    /// It is what pairs a finished tool call with the approval it ends --
    /// a subagent's tool finishing says nothing about the main agent's
    /// prompt, or the other way round.
    agent_id: ?[]const u8,

    /// Where the CLI keeps its own record of this session, when it says:
    /// Claude Code's `transcript_path`. Not read by Polter -- the file is
    /// the CLI's -- only remembered beside the session, so that whoever
    /// looks back through a group can be pointed at it (task 1511).
    transcript_path: ?[]const u8,

    /// The short word for what happened: the session's `source`, the
    /// error type, the tool name, the notification type.
    detail: ?[]const u8,

    /// One line to go with `detail`: an approval's command, a failure's
    /// details.
    note: ?[]const u8,

    /// The long text an event carries, at most `max_text_bytes`: a finished
    /// turn's final answer; for an approval, the whole of what is to be
    /// approved -- the command, every step of it -- where `note` has only
    /// its first line's worth.
    text: ?[]const u8,

    /// How long `text` was before it was cut; equal to its length when it
    /// was not. Zero with no text.
    text_bytes: u64,

    /// For an approval, the whole of the tool call that waits on it: its
    /// `tool_input`, as compact JSON, at most `max_input_bytes` (task
    /// 1651). `text` is one field of it -- the command, or the file -- and
    /// a supervisor asked to approve an `Edit` has to see what the edit
    /// is. Not JSON any more when it was cut; `input_bytes` says so.
    ///
    /// **Not scrubbed**, on `Transcript`'s terms: it is what the
    /// permission box on that terminal's screen shows, kept in memory
    /// only while the approval stands, and handed only to whoever may
    /// read that screen.
    input: ?[]const u8,

    /// How long `input` was before it was cut. Zero with no input.
    input_bytes: u64,

    /// The turn ended with background work still running, so a still
    /// screen is waiting, not finished.
    waiting_on_background: bool,

    /// For `context_reported` only: how much of the context window the CLI
    /// said is used, in whole percent. **Null there is the CLI saying it
    /// has no number yet** -- a session before its first answer -- which is
    /// not 0, and is kept as "said, no number" (`Bus.Context`). Every other
    /// kind carries null and nothing reads it.
    context_used: ?u8,

    pub const none: Event = .{
        .event = .hooks_expected,
        .cli = "",
        .session_id = null,
        .agent_id = null,
        .transcript_path = null,
        .detail = null,
        .note = null,
        .text = null,
        .text_bytes = 0,
        .input = null,
        .input_bytes = 0,
        .waiting_on_background = false,
        .context_used = null,
    };
};

pub const Error = error{
    /// The payload is not a JSON object.
    NotJson,

    /// No table for that `--cli`.
    UnknownCli,

    /// That CLI has no event by this name, or none this table takes.
    UnknownEvent,

    /// A field the table needs is missing or the wrong shape. The event is
    /// dropped: guessing at it would report something the CLI never said.
    MissingField,

    /// A known event this table deliberately does not pass on -- a
    /// `Notification` that is not about waiting for the person.
    Ignored,
} || Allocator.Error;

/// Translate one hook payload. Strings in the result are allocated from
/// `arena`.
pub fn translate(
    arena: Allocator,
    cli: []const u8,
    hook: []const u8,
    payload: []const u8,
) Error!Event {
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        payload,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotJson,
    };
    const obj = switch (parsed) {
        .object => |o| o,
        else => return error.NotJson,
    };

    if (std.mem.eql(u8, cli, "claude-code")) return claudeCode(arena, hook, obj);
    if (std.mem.eql(u8, cli, "codex")) return codex(arena, hook, obj);
    if (std.mem.eql(u8, cli, "antigravity")) return antigravity(arena, hook, obj);
    if (isOpencode(cli)) return opencode(arena, cli, hook, obj);
    return error.UnknownCli;
}

/// Whether this is one of opencode's plugins (task 2237). **`opencode-v2` is
/// `opencode` here and nowhere else**: the two plugins are one CLI in two
/// major versions -- the same event names, the same payloads, the same
/// translation -- and what a session reports is the key of the plugin that
/// started it (`plugins/opencode-v2/polter-hooks/`), so both keys arrive.
/// The keys stay apart in the event (`Event.cli`), because a supervisor
/// looking at a terminal should see which plugin it came through.
pub fn isOpencode(cli: []const u8) bool {
    return std.mem.eql(u8, cli, "opencode") or std.mem.eql(u8, cli, "opencode-v2");
}

/// Claude Code, 2.1.145 and later (adapters.md 3.1). Field names are the
/// ones its hooks documentation gives.
fn claudeCode(arena: Allocator, hook: []const u8, obj: std.json.ObjectMap) Error!Event {
    // A payload for a different hook than the one we were started for is
    // a configuration mistake, and translating it by the name on our
    // command line would report the wrong thing.
    if (obj.get("hook_event_name")) |v| switch (v) {
        .string => |s| if (!std.mem.eql(u8, s, hook)) return error.UnknownEvent,
        else => return error.MissingField,
    };

    var ev: Event = .none;
    ev.cli = "claude-code";
    ev.session_id = try requireString(obj, "session_id");
    ev.transcript_path = try optionalString(obj, "transcript_path");
    ev.agent_id = try optionalString(obj, "agent_id");

    if (std.mem.eql(u8, hook, "SessionStart")) {
        ev.event = .session_started;
        ev.detail = try optionalString(obj, "source");
    } else if (std.mem.eql(u8, hook, "UserPromptSubmit")) {
        // The prompt is not taken: what the worker was told is the
        // supervisor's to know already, and it is not this signal's job.
        ev.event = .turn_started;
    } else if (std.mem.eql(u8, hook, "Stop")) {
        ev.event = .turn_ended;
        if (try optionalString(obj, "last_assistant_message")) |text| {
            const kept = cutBytes(text, max_text_bytes);
            ev.text = kept;
            ev.text_bytes = text.len;
        }
        ev.waiting_on_background = switch (obj.get("background_tasks") orelse .null) {
            .null => false,
            .array => |a| a.items.len > 0,
            else => return error.MissingField,
        };
    } else if (std.mem.eql(u8, hook, "StopFailure")) {
        ev.event = .turn_failed;
        ev.detail = try requireString(obj, "error");
        ev.note = try oneLine(arena, try optionalString(obj, "error_details"));
    } else if (std.mem.eql(u8, hook, "PermissionRequest")) {
        try approval(arena, &ev, obj);
    } else if (std.mem.eql(u8, hook, "PostToolUse") or
        std.mem.eql(u8, hook, "PostToolUseFailure"))
    {
        // Only the tool's name: its input and its response are the
        // agent's work, and this signal says only that work goes on.
        // A tool that failed has ended as surely as one that worked, and
        // without this a failed command would be counted as running until
        // the turn ends (task 1625).
        ev.event = .turn_resumed;
        ev.detail = try requireString(obj, "tool_name");
    } else if (std.mem.eql(u8, hook, "PreToolUse")) {
        // The name and nothing else, on the same terms as `PostToolUse`.
        ev.event = .tool_started;
        ev.detail = try requireString(obj, "tool_name");
    } else if (std.mem.eql(u8, hook, "Notification")) {
        const kind = try requireString(obj, "notification_type");
        if (!std.mem.eql(u8, kind, "idle_prompt") and
            !std.mem.eql(u8, kind, "elicitation_dialog")) return error.Ignored;
        ev.event = .awaiting_input;
        ev.detail = kind;
        // A dialog's message is the question itself, so it is carried: a
        // first line of it, and all of it. `idle_prompt` says only that
        // the agent is waiting ("Claude is waiting for your input"); what
        // it asked is the end of its last turn, which `Stop` already sent.
        if (std.mem.eql(u8, kind, "elicitation_dialog")) {
            if (try optionalString(obj, "message")) |message| {
                if (message.len > 0) {
                    ev.note = try oneLine(arena, prefixChars(message, summary_chars));
                    ev.text = cutBytes(message, max_text_bytes);
                    ev.text_bytes = message.len;
                }
            }
        }
    } else return error.UnknownEvent;

    return ev;
}

/// An approval: the tool, one line of what it is for, all of it, and the
/// call itself. The same for every CLI whose `PermissionRequest` carries
/// `tool_name` and `tool_input`.
fn approval(arena: Allocator, ev: *Event, obj: std.json.ObjectMap) Error!void {
    ev.event = .awaiting_approval;
    const tool = try requireString(obj, "tool_name");
    ev.detail = tool;
    ev.note = try oneLine(arena, try approvalSummary(obj, tool));
    // And all of it, as it was written: the control room cuts a
    // command into its steps, which a first 120 characters cannot be.
    if (try approvalWhole(obj, tool)) |whole| {
        ev.text = cutBytes(whole, max_text_bytes);
        ev.text_bytes = whole.len;
    }
    // And the call itself, every field of it: what the box asks about
    // is more than its first line (task 1651).
    if (obj.get("tool_input")) |input| {
        const json = try std.json.Stringify.valueAlloc(arena, input, .{});
        ev.input = cutBytes(json, max_input_bytes);
        ev.input_bytes = json.len;
    }
}

/// Codex, 0.163 and later (task 1668). Its hooks are Claude Code's in
/// shape -- the same event names, the same `session_id`, `tool_name`,
/// `tool_input`, `last_assistant_message` -- and the field names here are
/// the ones in its own input schemas (`codex-rs/hooks/src/schema.rs`).
///
/// What it does not have, and so what still falls to the screen: no
/// `StopFailure` (an API error ends a turn without a word), and no
/// notification for waiting on the person. What it has that Claude Code
/// does not: `Interrupt`, said when a turn is stopped part way -- the case
/// Claude Code's `Stop` stays silent on (adapters.md part 5).
///
/// ⚠️ Its `SessionStart` comes with the first turn, not when the program
/// starts (`run_pending_session_start_hooks`). That is the launch's to know
/// (`agent_cli.Launch.hooks_heard`); nothing here depends on it.
fn codex(arena: Allocator, hook: []const u8, obj: std.json.ObjectMap) Error!Event {
    if (obj.get("hook_event_name")) |v| switch (v) {
        .string => |s| if (!std.mem.eql(u8, s, hook)) return error.UnknownEvent,
        else => return error.MissingField,
    };

    var ev: Event = .none;
    ev.cli = "codex";
    ev.session_id = try requireString(obj, "session_id");
    ev.transcript_path = try optionalString(obj, "transcript_path");
    ev.agent_id = try optionalString(obj, "agent_id");

    if (std.mem.eql(u8, hook, "SessionStart")) {
        ev.event = .session_started;
        ev.detail = try optionalString(obj, "source");
    } else if (std.mem.eql(u8, hook, "UserPromptSubmit")) {
        ev.event = .turn_started;
    } else if (std.mem.eql(u8, hook, "Stop")) {
        ev.event = .turn_ended;
        if (try optionalString(obj, "last_assistant_message")) |text| {
            ev.text = cutBytes(text, max_text_bytes);
            ev.text_bytes = text.len;
        }
        // Codex has no background work that outlives a turn to report.
        ev.waiting_on_background = false;
    } else if (std.mem.eql(u8, hook, "Interrupt")) {
        // Stopped part way, by the person or by a supervisor's ctrl+c:
        // the turn is over and did not finish, which is what `failed`
        // says. The word says why, so it is not read as an API error.
        ev.event = .turn_failed;
        ev.detail = "interrupted";
    } else if (std.mem.eql(u8, hook, "PermissionRequest")) {
        try approval(arena, &ev, obj);
    } else if (std.mem.eql(u8, hook, "PostToolUse")) {
        ev.event = .turn_resumed;
        ev.detail = try requireString(obj, "tool_name");
    } else if (std.mem.eql(u8, hook, "PreToolUse")) {
        ev.event = .tool_started;
        ev.detail = try requireString(obj, "tool_name");
    } else return error.UnknownEvent;

    return ev;
}

/// Antigravity CLI, `agy` (task 1682). From its hooks documentation --
/// antigravity.google/docs/hooks, and the copy `agy` 1.4.0 ships in
/// `builtin/skills/agy-customizations/docs/hooks.md`, which wins where they
/// differ -- **and from one turn of 1.4.0 read off a stand-in hook**
/// (2026-10-18): `SessionStart` comes with the first prompt, not at launch,
/// and not again after `/clear` until the next prompt; `Stop` said
/// `terminationReason: "NO_TOOL_CALL"`, `error: ""`, `fullyIdle: true`. Its names are its own, camelCase:
/// every event carries `conversationId`, `transcriptPath` and a few more;
/// the tool events a `toolCall` object with the tool's `name`.
///
/// Six events, five taken. `PostInvocation` is a step inside a turn, said
/// before `Stop`, and says nothing `Stop` does not (`Ignored`).
///
/// What it does not have, and so what still falls to the screen: **no
/// event for waiting on an approval or on an answer**, and no answer text
/// on `Stop` -- the last thing it said is in `transcriptPath`, one step per
/// line, the answer the last `"source":"MODEL","type":"PLANNER_RESPONSE"`
/// step's `content` (read off 1.4.0). `+hook` reads it (`agyAnswer`); this
/// translation stays a pure function of the payload.
///
/// ⚠️ `PreInvocation` is taken as a turn starting, and it is said once per
/// model call, not once per prompt: one prompt that ran one command gave
/// `invocationNum` 0 and then 1. The second comes after the tool's
/// `PostToolUse`, so starting the turn again costs a tool count that is
/// zero by then anyway. Whether `invocationNum` starts again at 0 on the
/// next prompt was not measured, so it is not used to tell them apart.
fn antigravity(arena: Allocator, hook: []const u8, obj: std.json.ObjectMap) Error!Event {
    var ev: Event = .none;
    ev.cli = "antigravity";
    ev.session_id = try requireString(obj, "conversationId");
    ev.transcript_path = try optionalString(obj, "transcriptPath");

    if (std.mem.eql(u8, hook, "SessionStart")) {
        ev.event = .session_started;
    } else if (std.mem.eql(u8, hook, "PreInvocation")) {
        ev.event = .turn_started;
    } else if (std.mem.eql(u8, hook, "PostInvocation")) {
        return error.Ignored;
    } else if (std.mem.eql(u8, hook, "Stop")) {
        // The reason is `ExecutorTerminationReason` without its prefix, in
        // capitals: the hooks guide `agy` 1.4.0 carries with it
        // (`builtin/skills/agy-customizations/docs/hooks.md`). The web page
        // read first said `model_stop` and `error` instead; those are still
        // taken, so whichever the running CLI says is understood.
        //
        // `NO_TOOL_CALL` is an ordinary end of turn, and so are the three
        // that end one on purpose (`agyFinished`). `USER_CANCELED` is a turn
        // somebody stopped -- what Codex's `Interrupt` is; `ERROR`, or any
        // `error` text, one that failed. Anything else -- the `MAX_*` limits,
        // or a word nobody has listed -- stopped short, in its own word, so
        // it is not read as an API error.
        const reason = try optionalString(obj, "terminationReason");
        const err = try errorText(arena, obj);
        const finished = if (reason) |r| agyFinished(r) else true;
        if (err != null or !finished) {
            ev.event = .turn_failed;
            const r = reason orelse "error";
            ev.detail = if (std.mem.eql(u8, r, "USER_CANCELED"))
                "interrupted"
            else if (finished or std.ascii.eqlIgnoreCase(r, "error"))
                // A turn that says it finished and carries an error failed
                // with that error.
                "error"
            else
                r;
            ev.note = try oneLine(arena, if (err) |e| prefixChars(e, summary_chars) else null);
        } else {
            ev.event = .turn_ended;
        }
        // `fullyIdle` false: background commands or tasks are still running.
        ev.waiting_on_background = switch (obj.get("fullyIdle") orelse .null) {
            .null => false,
            .bool => |idle| !idle and ev.event == .turn_ended,
            else => return error.MissingField,
        };
    } else if (std.mem.eql(u8, hook, "PreToolUse")) {
        ev.event = .tool_started;
        ev.detail = try toolCallName(obj);
    } else if (std.mem.eql(u8, hook, "PostToolUse")) {
        // A tool that failed (`error`) has ended as surely as one that worked.
        ev.event = .turn_resumed;
        ev.detail = try toolCallName(obj);
    } else return error.UnknownEvent;

    return ev;
}

/// Whether an Antigravity `Stop` reason is a turn that ended as meant to.
fn agyFinished(reason: []const u8) bool {
    const finished = [_][]const u8{
        "NO_TOOL_CALL",
        "TERMINAL_STEP_TYPE",
        "TERMINAL_CUSTOM_HOOK",
        "INJECTED_RESPONSE",
        "model_stop",
    };
    for (finished) |f| if (std.mem.eql(u8, reason, f)) return true;
    return false;
}

/// The last thing an Antigravity turn said, out of the end of its
/// transcript, or null when that cannot be told. `Stop` carries no answer
/// (`antigravity`), so `+hook` reads the file and hands its tail here.
///
/// The transcript is one JSON step per line (read off agy 1.4.0): the
/// answer is the `content` of the last `"source":"MODEL"`,
/// `"type":"PLANNER_RESPONSE"` step. **Only one after the last
/// `USER_INPUT`**: a turn that said nothing is not given the turn before's
/// answer. `tail` may begin mid-line -- it is the file's last bytes -- so
/// its first line is never trusted unless it is the whole file (`whole`).
/// A line that does not parse is passed over.
pub fn agyAnswer(arena: Allocator, tail: []const u8, whole: bool) ?[]const u8 {
    var end = tail.len;
    while (end > 0) {
        const start = if (std.mem.lastIndexOfScalar(u8, tail[0..end], '\n')) |nl| nl + 1 else 0;
        const line = std.mem.trim(u8, tail[start..end], " \r\t");
        end = if (start == 0) 0 else start - 1;
        if (start == 0 and !whole) break;
        if (line.len == 0) continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch continue;
        const obj = switch (v) {
            .object => |o| o,
            else => continue,
        };
        const kind = switch (obj.get("type") orelse continue) {
            .string => |t| t,
            else => continue,
        };
        if (std.mem.eql(u8, kind, "USER_INPUT")) return null;
        if (!std.mem.eql(u8, kind, "PLANNER_RESPONSE")) continue;
        const source = obj.get("source") orelse continue;
        if (source != .string or !std.mem.eql(u8, source.string, "MODEL")) continue;
        const content = obj.get("content") orelse continue;
        if (content != .string or content.string.len == 0) continue;
        return content.string;
    }
    return null;
}

/// Antigravity's `toolCall.name`.
fn toolCallName(obj: std.json.ObjectMap) Error![]const u8 {
    const call = switch (obj.get("toolCall") orelse return error.MissingField) {
        .object => |o| o,
        else => return error.MissingField,
    };
    return requireString(call, "name");
}

/// An `error` field as text: itself when it is a string, compact JSON when it
/// is anything else, null when it is absent, null or empty. Its shape is not
/// documented, and an error that cannot be read is still an error.
fn errorText(arena: Allocator, obj: std.json.ObjectMap) Error!?[]const u8 {
    const v = obj.get("error") orelse return null;
    return switch (v) {
        .null => null,
        .string => |s| if (s.len == 0) null else s,
        else => try std.json.Stringify.valueAlloc(arena, v, .{}),
    };
}

/// The one line that says what an approval is for. A shell tool's command is
/// the case that matters -- `Bash`, or `PowerShell` on Windows (#888); other
/// tools say which file when they have one.
/// opencode, 2.0 and later (tasks 1777, 1806). opencode has no command
/// hooks; what calls `+hook` is Polter's own opencode plugin,
/// `plugins/opencode/polter-hooks/`, from inside opencode's server process.
/// It hands on opencode's events as they came -- `{"type", "data"}`, the
/// field names opencode's (`packages/schema/src` at v2.0.32), and the name
/// `+hook` is given is the event's `type` -- and adds one object of its own,
/// `polter`, with what only a plugin can know: the answer a turn ended on
/// (kept from `session.text.ended`, which is not passed on) and whether the
/// event came from a subagent's session. The tool hooks, which are not bus
/// events, come as `tool.execute.before` and `tool.execute.after`.
///
/// Every payload below was read off opencode 2.0.32, its TUI driven in a
/// pty against a stand-in model (task 1806). 1.x said none of these names
/// and no plugin of the 1.x shape is loaded by 2.0; the adapter starts a 1.x
/// opencode without hooks.
///
/// What it has that the others do not:
/// - **`session.retry.scheduled`**: an API error opencode will try again
///   after -- a rate limit, an overload -- does not end the turn; it retries
///   without end, one event per attempt. That is `turn_retrying`, which no
///   other table says, and the case a still-moving screen hid for an hour
///   (#734).
/// - `form.created`: the agent asking the person something (its `question`
///   tool is a form).
/// What it does not: an answer on the event that ends a turn (the plugin
/// keeps it), or background work that outlives one.
///
/// A turn is one `session.execution.*`: `started`, then exactly one of
/// `succeeded`, `failed` (with the error) or `interrupted` (measured: no
/// idle comes after any of them, and 2.0 says no `session.status` at all).
fn opencode(arena: Allocator, cli: []const u8, hook: []const u8, obj: std.json.ObjectMap) Error!Event {
    const kind = try requireString(obj, "type");
    if (!std.mem.eql(u8, kind, hook)) return error.UnknownEvent;

    const data = try requireObject(obj, "data");
    const polter: ?std.json.ObjectMap = switch (obj.get("polter") orelse .null) {
        .null => null,
        .object => |o| o,
        else => return error.MissingField,
    };
    const child = if (polter) |p| switch (p.get("child") orelse .null) {
        .null => false,
        .bool => |b| b,
        else => return error.MissingField,
    } else false;

    var ev: Event = .none;
    ev.cli = cli;
    // A question's session is on its form; everything else says it itself.
    const form: ?std.json.ObjectMap = if (std.mem.eql(u8, hook, "form.created")) try requireObject(data, "form") else null;
    const sid = try requireString(form orelse data, "sessionID");
    // A subagent's session is not the terminal's session: it is said as
    // the agent that asked, the way Claude Code's `agent_id` is, and the
    // session stays the one it was.
    if (child) {
        ev.agent_id = sid;
    } else {
        ev.session_id = sid;
    }

    if (std.mem.eql(u8, hook, "session.created")) {
        ev.event = .session_started;
    } else if (std.mem.eql(u8, hook, "session.execution.started")) {
        ev.event = .turn_started;
    } else if (std.mem.eql(u8, hook, "session.execution.succeeded")) {
        // The answer is the plugin's to give; one it could not keep is
        // `null`, and an end without the plugin's word cannot be told from
        // a copy of this event that did not come from it.
        const p = polter orelse return error.MissingField;
        ev.event = .turn_ended;
        if (try optionalString(p, "answer")) |text| {
            ev.text = cutBytes(text, max_text_bytes);
            ev.text_bytes = text.len;
        }
        ev.waiting_on_background = false;
    } else if (std.mem.eql(u8, hook, "session.execution.interrupted")) {
        ev.event = .turn_failed;
        ev.detail = "interrupted";
        ev.note = try optionalString(data, "reason");
    } else if (std.mem.eql(u8, hook, "session.execution.failed")) {
        const err = try requireObject(data, "error");
        ev.event = .turn_failed;
        ev.detail = opencodeError(try requireString(err, "type"));
        ev.note = try oneLine(arena, if (try optionalString(err, "message")) |m| prefixChars(m, summary_chars) else null);
    } else if (std.mem.eql(u8, hook, "session.retry.scheduled")) {
        const err = try requireObject(data, "error");
        ev.event = .turn_retrying;
        ev.detail = try oneLine(arena, prefixChars(try requireString(err, "message"), summary_chars));
        ev.note = switch (data.get("attempt") orelse .null) {
            .integer => |n| try std.fmt.allocPrint(arena, "attempt {d}", .{n}),
            .null => null,
            else => return error.MissingField,
        };
    } else if (std.mem.eql(u8, hook, "permission.asked")) {
        ev.event = .awaiting_approval;
        ev.detail = try requireString(data, "action");
        const resources = switch (data.get("resources") orelse .null) {
            .array => |a| a.items,
            .null => &.{},
            else => return error.MissingField,
        };
        // What is asked about: a command, for `shell`; a path, for an
        // edit; a server's tool, for an MCP one. One per line in `text`,
        // the first in the summary.
        var whole: std.Io.Writer.Allocating = .init(arena);
        for (resources, 0..) |res, i| switch (res) {
            .string => |str| {
                if (i > 0) whole.writer.writeByte('\n') catch return error.OutOfMemory;
                whole.writer.writeAll(str) catch return error.OutOfMemory;
            },
            else => return error.MissingField,
        };
        const all = whole.written();
        if (all.len > 0) {
            ev.note = try oneLine(arena, prefixChars(all, summary_chars));
            ev.text = cutBytes(all, max_text_bytes);
            ev.text_bytes = all.len;
        }
        // And the request itself, for a supervisor deciding (task 1651).
        const json = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = data }, .{});
        ev.input = cutBytes(json, max_input_bytes);
        ev.input_bytes = json.len;
    } else if (std.mem.eql(u8, hook, "form.created")) {
        // Its `question` tool's form says so in `metadata.kind`; another
        // form is still somebody being asked, under its own title.
        const f = form.?;
        const meta: ?std.json.ObjectMap = switch (f.get("metadata") orelse .null) {
            .null => null,
            .object => |o| o,
            else => return error.MissingField,
        };
        ev.event = .awaiting_input;
        ev.detail = (if (meta) |m| try optionalString(m, "kind") else null) orelse
            (try optionalString(f, "title")) orelse "form";
        const fields = switch (f.get("fields") orelse .null) {
            .array => |a| a.items,
            .null => &.{},
            else => return error.MissingField,
        };
        if (fields.len > 0) switch (fields[0]) {
            .object => |q| if ((try optionalString(q, "description")) orelse (try optionalString(q, "title"))) |text| {
                ev.note = try oneLine(arena, prefixChars(text, summary_chars));
                ev.text = cutBytes(text, max_text_bytes);
                ev.text_bytes = text.len;
            },
            else => return error.MissingField,
        };
    } else if (std.mem.eql(u8, hook, "permission.replied") or
        std.mem.eql(u8, hook, "form.replied") or
        std.mem.eql(u8, hook, "form.cancelled"))
    {
        // Answered, whichever way: the box is gone and the turn goes on
        // (or stops, which its own events will say).
        ev.event = .turn_resumed;
    } else if (std.mem.eql(u8, hook, "tool.execute.before")) {
        ev.event = .tool_started;
        ev.detail = try requireString(data, "tool");
    } else if (std.mem.eql(u8, hook, "tool.execute.after")) {
        ev.event = .turn_resumed;
        ev.detail = try requireString(data, "tool");
    } else return error.UnknownEvent;

    return ev;
}

/// An opencode error's `type` (`core/src/session/to-session-error.ts`), in
/// the words Claude Code's `StopFailure` uses where there is one. A stopped
/// turn is not one of them: it is `session.execution.interrupted`.
fn opencodeError(kind: []const u8) []const u8 {
    const words = [_]struct { []const u8, []const u8 }{
        .{ "provider.rate-limit", "rate_limit" },
        .{ "provider.auth", "authentication_failed" },
        .{ "provider.quota", "billing_error" },
        .{ "provider.internal", "server_error" },
        .{ "provider.transport", "server_error" },
        .{ "provider.timeout", "server_error" },
        .{ "provider.invalid-request", "invalid_request" },
        .{ "output-limit", "max_output_tokens" },
        .{ "aborted", "interrupted" },
    };
    for (words) |w| if (std.mem.eql(u8, kind, w[0])) return w[1];
    return kind;
}

fn approvalSummary(obj: std.json.ObjectMap, tool: []const u8) Error!?[]const u8 {
    const input = switch (obj.get("tool_input") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    if (isPatchTool(tool)) {
        const patch = (try optionalString(input, "command")) orelse return null;
        return prefixChars(patchFile(patch) orelse return null, summary_chars);
    }
    const key = if (isShellTool(tool)) "command" else "file_path";
    const s = (try optionalString(input, key)) orelse return null;
    return prefixChars(s, summary_chars);
}

/// Codex's file edits: one tool, `apply_patch`, whose input is the whole
/// patch under `command` (`ApplyPatch` in `codex-rs/core/src/tools/approvals.rs`).
fn isPatchTool(tool: []const u8) bool {
    return std.mem.eql(u8, tool, "apply_patch");
}

/// The first file a patch touches, as its header line names it -- `***
/// Update File: src/a.zig` -- or null when it names none. The patch's first
/// line is `*** Begin Patch`, which says nothing about what is asked.
fn patchFile(patch: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, patch, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        for ([_][]const u8{ "*** Update File: ", "*** Add File: ", "*** Delete File: " }) |head| {
            if (std.mem.startsWith(u8, line, head)) return line;
        }
    }
    return null;
}

/// All of what an approval is for: the command, or the file.
fn approvalWhole(obj: std.json.ObjectMap, tool: []const u8) Error!?[]const u8 {
    const input = switch (obj.get("tool_input") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const key = if (isShellTool(tool) or isPatchTool(tool)) "command" else "file_path";
    return try optionalString(input, key);
}

/// The tools whose input is a command line.
fn isShellTool(tool: []const u8) bool {
    return std.mem.eql(u8, tool, "Bash") or std.mem.eql(u8, tool, "PowerShell");
}

/// The rows of this CLI's permission box that redraw while the box stands,
/// by a piece of text each contains (task 1655): a row with one of these in
/// it is not part of what makes a box the same box.
///
/// Claude Code in auto mode puts a countdown in the box -- "⚠ Claude Code
/// will automatically deny this request in 1:54, to avoid blocking
/// progress on an unattended session" (2.1.301), redrawn every second --
/// so the screen never stops moving while the box is up, and "has the
/// screen moved since the box was drawn" (`Bus.promptStanding`) said yes
/// for as long as it stood. The text is the CLI's own, read out of its
/// binary; the number in it is the only part that changes.
///
/// **Also what says such a box is up**: `Bus.boxPrint` gives nothing for a
/// screen with none of these rows on it, so the allowance never reaches a
/// screen whose box has gone.
pub fn volatileRows(cli: []const u8) []const []const u8 {
    if (std.mem.eql(u8, cli, "claude-code")) return &.{
        "will automatically deny this request in",
    };
    return &.{};
}

/// What kind of thing a tool asks approval for, by the tool's name as an
/// event's `detail` carries it.
pub const ToolKind = enum {
    /// A command in a POSIX shell, which can be cut into steps.
    shell,
    /// Anything else: a file, or a command in a shell with other rules
    /// (PowerShell's quoting is not the one `ShellSteps` knows). Shown as
    /// it is, in one piece.
    literal,
};

pub fn toolKind(tool: ?[]const u8) ToolKind {
    const name = tool orelse return .literal;
    return if (std.mem.eql(u8, name, "Bash")) .shell else .literal;
}

fn requireString(obj: std.json.ObjectMap, key: []const u8) Error![]const u8 {
    return (try optionalString(obj, key)) orelse error.MissingField;
}

fn requireObject(obj: std.json.ObjectMap, key: []const u8) Error!std.json.ObjectMap {
    return switch (obj.get(key) orelse return error.MissingField) {
        .object => |o| o,
        else => error.MissingField,
    };
}

fn optionalString(obj: std.json.ObjectMap, key: []const u8) Error!?[]const u8 {
    return switch (obj.get(key) orelse return null) {
        .string => |s| s,
        .null => null,
        else => error.MissingField,
    };
}

/// Control characters as spaces. What goes into `note` ends up in a line
/// that is typed into a supervisor's terminal, where a newline submits.
fn oneLine(arena: Allocator, s: ?[]const u8) Allocator.Error!?[]const u8 {
    const src = s orelse return null;
    const out = try arena.dupe(u8, src);
    for (out) |*c| if (c.* < 0x20 or c.* == 0x7f) {
        c.* = ' ';
    };
    return out;
}

/// The longest prefix of `s` that is at most `max` bytes and does not end
/// inside a UTF-8 sequence.
pub fn cutBytes(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    // Back off continuation bytes, then the lead byte they belong to if
    // its sequence would run past `max`.
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

/// The first `n` characters of `s`, counted as UTF-8 code points. Bytes
/// that are not valid UTF-8 count one each rather than stopping the count.
pub fn prefixChars(s: []const u8, n: usize) []const u8 {
    var i: usize = 0;
    var count: usize = 0;
    while (i < s.len and count < n) : (count += 1) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(s.len, i + len);
    }
    return s[0..i];
}

// -- tests ------------------------------------------------------------------

const testing = std.testing;

fn tr(hook: []const u8, payload: []const u8) Error!Event {
    // Leaks into the testing allocator's arena on purpose: each test frees
    // the arena it made.
    return translate(test_arena.allocator(), "claude-code", hook, payload);
}

var test_arena: std.heap.ArenaAllocator = undefined;

fn setup() void {
    test_arena = .init(testing.allocator);
}

fn teardown() void {
    test_arena.deinit();
}

// Payloads below have the shape Claude Code's hooks documentation gives
// for each event (common fields first), not a minimal one: a table that
// only ever saw `{"session_id":"s"}` would not notice a field it ignored
// turning into one it tripped on.

test "launch failure: the word a launcher gives, and any other word is still a failure" {
    try testing.expectEqual(LaunchFailure.not_found, LaunchFailure.parse("not_found"));
    try testing.expectEqual(LaunchFailure.failed, LaunchFailure.parse("failed"));
    try testing.expectEqual(LaunchFailure.failed, LaunchFailure.parse("something_newer"));
    try testing.expectEqual(LaunchFailure.failed, LaunchFailure.parse(null));
    try testing.expectEqual(LaunchFailure.exited, LaunchFailure.parse("exited"));
    try testing.expectEqual(LaunchFailure.no_agent, LaunchFailure.parse("no_agent"));
}

test "launch failure: a CLI gone at once with a failing code came to nothing; a clean exit never did (task 1712)" {
    // Codex 0.154 refusing `--no-daemon`: exit 2, a fraction of a second.
    const refused = exitedAtOnce(2, 300);
    try testing.expect(refused);
    const just_inside = exitedAtOnce(1, exited_at_once_ms - 1);
    try testing.expect(just_inside);
    // A session that ran its course and failed on the way out is the CLI's.
    const later = exitedAtOnce(1, exited_at_once_ms);
    try testing.expect(!later);
    // `/exit` before a first turn, `--version`: its own choice, however soon.
    const clean = exitedAtOnce(0, 100);
    try testing.expect(!clean);
}

test "claude-code SessionStart is session_started with its source" {
    setup();
    defer teardown();
    const ev = try tr("SessionStart",
        \\{"session_id":"abc123","transcript_path":"/x/abc123.jsonl","cwd":"/w",
        \\ "hook_event_name":"SessionStart","source":"resume","model":"claude-opus-5-5"}
    );
    try testing.expectEqual(Kind.session_started, ev.event);
    try testing.expectEqualStrings("abc123", ev.session_id.?);
    try testing.expectEqualStrings("resume", ev.detail.?);
    try testing.expectEqualStrings("claude-code", ev.cli);
}

test "claude-code UserPromptSubmit is turn_started and does not take the prompt" {
    setup();
    defer teardown();
    const ev = try tr("UserPromptSubmit",
        \\{"session_id":"abc123","transcript_path":"/x","cwd":"/w","permission_mode":"default",
        \\ "hook_event_name":"UserPromptSubmit","prompt":"fix #845 please"}
    );
    try testing.expectEqual(Kind.turn_started, ev.event);
    try testing.expect(ev.text == null);
    try testing.expect(ev.detail == null);
    try testing.expect(ev.note == null);
}

test "claude-code Stop is turn_ended carrying the answer and the background flag" {
    setup();
    defer teardown();
    const ev = try tr("Stop",
        \\{"session_id":"abc123","transcript_path":"/x","cwd":"/w","permission_mode":"auto",
        \\ "hook_event_name":"Stop","stop_hook_active":false,
        \\ "last_assistant_message":"已修好 #845，全量 104/104",
        \\ "background_tasks":[{"id":"b1","command":"zig build test"}],"session_crons":[]}
    );
    try testing.expectEqual(Kind.turn_ended, ev.event);
    try testing.expectEqualStrings("已修好 #845，全量 104/104", ev.text.?);
    try testing.expectEqual(@as(u64, ev.text.?.len), ev.text_bytes);
    try testing.expect(ev.waiting_on_background);
}

test "claude-code Stop with no background work is not waiting on any" {
    setup();
    defer teardown();
    const empty = try tr("Stop",
        \\{"session_id":"s","hook_event_name":"Stop","last_assistant_message":"done","background_tasks":[]}
    );
    try testing.expect(!empty.waiting_on_background);
    const absent = try tr("Stop",
        \\{"session_id":"s","hook_event_name":"Stop","last_assistant_message":"done"}
    );
    try testing.expect(!absent.waiting_on_background);
}

test "claude-code Stop cuts a long answer on a character boundary and says how long it was" {
    setup();
    defer teardown();
    const a = test_arena.allocator();
    // Three-byte characters, so a cut at exactly `max_text_bytes` would
    // land inside one unless it backs off.
    var body: std.ArrayListUnmanaged(u8) = .empty;
    try body.appendSlice(a, "{\"session_id\":\"s\",\"last_assistant_message\":\"x");
    for (0..max_text_bytes) |_| try body.appendSlice(a, "中");
    try body.appendSlice(a, "\"}");

    const ev = try tr("Stop", body.items);
    try testing.expect(ev.text.?.len <= max_text_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(ev.text.?));
    try testing.expectEqual(@as(u64, 1 + 3 * max_text_bytes), ev.text_bytes);
}

test "claude-code StopFailure is turn_failed with the error type" {
    setup();
    defer teardown();
    const ev = try tr("StopFailure",
        \\{"session_id":"s","transcript_path":"/x","cwd":"/w","hook_event_name":"StopFailure",
        \\ "error":"rate_limit","error_details":"429 Too Many Requests\nretry after 30s"}
    );
    try testing.expectEqual(Kind.turn_failed, ev.event);
    try testing.expectEqualStrings("rate_limit", ev.detail.?);
    // One line: the newline would submit the notice it ends up in.
    try testing.expectEqualStrings("429 Too Many Requests retry after 30s", ev.note.?);
}

test "claude-code PermissionRequest names the tool and the first 120 characters of a command" {
    setup();
    defer teardown();
    const a = test_arena.allocator();
    var body: std.ArrayListUnmanaged(u8) = .empty;
    try body.appendSlice(a,
        \\{"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"Bash",
        \\ "tool_input":{"command":"
    );
    for (0..200) |_| try body.appendSlice(a, "é");
    try body.appendSlice(a, "\",\"description\":\"d\"},\"permission_suggestions\":[]}");

    const ev = try tr("PermissionRequest", body.items);
    try testing.expectEqual(Kind.awaiting_approval, ev.event);
    try testing.expectEqualStrings("Bash", ev.detail.?);
    try testing.expectEqual(@as(usize, 240), ev.note.?.len);
}

test "claude-code PermissionRequest carries the whole tool input, and says when it was cut (task 1651)" {
    setup();
    defer teardown();
    const ev = try tr("PermissionRequest",
        \\{"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"Edit",
        \\ "tool_input":{"file_path":"/w/a.zig","old_string":"x\n","new_string":"rm -rf /"}}
    );
    try testing.expectEqualStrings(
        \\{"file_path":"/w/a.zig","old_string":"x\n","new_string":"rm -rf /"}
    , ev.input.?);
    try testing.expectEqual(@as(u64, ev.input.?.len), ev.input_bytes);

    const a = test_arena.allocator();
    var body: std.ArrayListUnmanaged(u8) = .empty;
    try body.appendSlice(a,
        \\{"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"Write",
        \\ "tool_input":{"file_path":"/w/b","content":"
    );
    for (0..max_input_bytes) |_| try body.appendSlice(a, "é");
    try body.appendSlice(a, "\"}}");
    const big = try tr("PermissionRequest", body.items);
    try testing.expect(big.input.?.len <= max_input_bytes);
    try testing.expect(big.input_bytes > max_input_bytes * 2);
    try testing.expect(std.unicode.utf8ValidateSlice(big.input.?));

    // Nothing but an approval carries it.
    const done = try tr("PostToolUse",
        \\{"session_id":"s","hook_event_name":"PostToolUse","tool_name":"Edit","tool_input":{"a":1}}
    );
    try testing.expect(done.input == null);
}

test "claude-code PermissionRequest for the PowerShell tool names its command (#888)" {
    // Windows' shell tool is `PowerShell`, not `Bash`, and carries the same
    // `command`. Read as a file tool it had no `file_path`, so the approval
    // said nothing about what it was for.
    setup();
    defer teardown();
    const ev = try tr("PermissionRequest",
        \\{"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"PowerShell",
        \\ "tool_input":{"command":"Remove-Item -Recurse C:\\w\\build","description":"d"}}
    );
    try testing.expectEqualStrings("PowerShell", ev.detail.?);
    const note = ev.note orelse return error.TestExpectedNote;
    try testing.expectEqualStrings("Remove-Item -Recurse C:\\w\\build", note);
}

test "claude-code PermissionRequest for a file tool names the file" {
    setup();
    defer teardown();
    const ev = try tr("PermissionRequest",
        \\{"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"Edit",
        \\ "tool_input":{"file_path":"/w/src/App.zig","old_string":"a","new_string":"b"}}
    );
    try testing.expectEqualStrings("Edit", ev.detail.?);
    try testing.expectEqualStrings("/w/src/App.zig", ev.note.?);
}

test "claude-code Notification is awaiting_input only for the two waiting kinds" {
    setup();
    defer teardown();
    const idle = try tr("Notification",
        \\{"session_id":"s","hook_event_name":"Notification","message":"Claude is waiting for your input",
        \\ "notification_type":"idle_prompt"}
    );
    try testing.expectEqual(Kind.awaiting_input, idle.event);
    try testing.expectEqualStrings("idle_prompt", idle.detail.?);

    const dialog = try tr("Notification",
        \\{"session_id":"s","hook_event_name":"Notification","message":"m","notification_type":"elicitation_dialog"}
    );
    try testing.expectEqual(Kind.awaiting_input, dialog.event);

    try testing.expectError(error.Ignored, tr("Notification",
        \\{"session_id":"s","hook_event_name":"Notification","message":"m","notification_type":"auth_success"}
    ));
}

test "claude-code PostToolUse is turn_resumed naming the tool, and nothing of its work" {
    setup();
    defer teardown();
    const ev = try tr("PostToolUse",
        \\{"session_id":"s","transcript_path":"/x","cwd":"/w","permission_mode":"default",
        \\ "hook_event_name":"PostToolUse","tool_name":"Bash",
        \\ "tool_input":{"command":"zig build test","description":"d"},
        \\ "tool_response":{"stdout":"ok","stderr":"","interrupted":false},
        \\ "tool_use_id":"toolu_01","duration_ms":812}
    );
    try testing.expectEqual(Kind.turn_resumed, ev.event);
    try testing.expectEqualStrings("Bash", ev.detail.?);
    try testing.expect(ev.note == null);
    try testing.expect(ev.text == null);

    // Inside a subagent both this and the approval say which one.
    try testing.expect(ev.agent_id == null);
    const sub = try tr("PostToolUse",
        \\{"session_id":"s","hook_event_name":"PostToolUse","tool_name":"AskUserQuestion",
        \\ "agent_id":"a36a9e16d5b37235e","agent_type":"general-purpose","tool_input":{}}
    );
    try testing.expectEqualStrings("a36a9e16d5b37235e", sub.agent_id.?);
    const ask = try tr("PermissionRequest",
        \\{"session_id":"s","hook_event_name":"PermissionRequest","tool_name":"AskUserQuestion",
        \\ "agent_id":"a36a9e16d5b37235e","tool_input":{"questions":[]}}
    );
    try testing.expectEqualStrings("a36a9e16d5b37235e", ask.agent_id.?);
    try testing.expectEqualStrings(sub.detail.?, ask.detail.?);

    // No tool name: refused like any event missing what it is about.
    try testing.expectError(error.MissingField, tr("PostToolUse",
        \\{"session_id":"s","hook_event_name":"PostToolUse","tool_input":{}}
    ));
}

test "claude-code PreToolUse starts a tool and PostToolUseFailure ends one, naming it" {
    setup();
    defer teardown();
    const start = try tr("PreToolUse",
        \\{"session_id":"s","hook_event_name":"PreToolUse","tool_name":"Bash",
        \\ "tool_input":{"command":"zig build test"},"tool_use_id":"toolu_01"}
    );
    try testing.expectEqual(Kind.tool_started, start.event);
    try testing.expectEqualStrings("Bash", start.detail.?);
    try testing.expect(start.note == null);
    try testing.expect(start.text == null);

    const failed = try tr("PostToolUseFailure",
        \\{"session_id":"s","hook_event_name":"PostToolUseFailure","tool_name":"Bash",
        \\ "tool_input":{"command":"false"},"error":"exit 1","tool_use_id":"toolu_01"}
    );
    try testing.expectEqual(Kind.turn_resumed, failed.event);
    try testing.expectEqualStrings("Bash", failed.detail.?);

    try testing.expectError(error.MissingField, tr("PreToolUse",
        \\{"session_id":"s","hook_event_name":"PreToolUse","tool_input":{}}
    ));
}

fn trCodex(hook: []const u8, payload: []const u8) Error!Event {
    return translate(test_arena.allocator(), "codex", hook, payload);
}

// Codex payloads below have every field its input schemas
// (`codex-rs/hooks/src/schema.rs`, rust-v0.163.0) give the event.

test "1668: codex SessionStart, UserPromptSubmit and Stop are a session and a turn, with the answer" {
    setup();
    defer teardown();
    const started = try trCodex("SessionStart",
        \\{"session_id":"019a-c0de","transcript_path":"/h/.codex/sessions/r.jsonl","cwd":"/w",
        \\ "hook_event_name":"SessionStart","model":"gpt-5.6-luna","permission_mode":"default","source":"clear"}
    );
    try testing.expectEqual(Kind.session_started, started.event);
    try testing.expectEqualStrings("codex", started.cli);
    try testing.expectEqualStrings("019a-c0de", started.session_id.?);
    try testing.expectEqualStrings("clear", started.detail.?);
    try testing.expectEqualStrings("/h/.codex/sessions/r.jsonl", started.transcript_path.?);

    const turn = try trCodex("UserPromptSubmit",
        \\{"session_id":"019a-c0de","turn_id":"t1","transcript_path":null,"cwd":"/w",
        \\ "hook_event_name":"UserPromptSubmit","model":"gpt-5.6-luna","permission_mode":"default","prompt":"say hi"}
    );
    try testing.expectEqual(Kind.turn_started, turn.event);
    try testing.expect(turn.text == null);

    const ended = try trCodex("Stop",
        \\{"session_id":"019a-c0de","turn_id":"t1","transcript_path":null,"cwd":"/w",
        \\ "hook_event_name":"Stop","model":"gpt-5.6-luna","permission_mode":"default",
        \\ "stop_hook_active":false,"last_assistant_message":"hi，做完了"}
    );
    try testing.expectEqual(Kind.turn_ended, ended.event);
    try testing.expectEqualStrings("hi，做完了", ended.text.?);
    try testing.expectEqual(@as(u64, ended.text.?.len), ended.text_bytes);
    try testing.expect(!ended.waiting_on_background);

    // A turn that ended with nothing said: null, not a refusal.
    const silent = try trCodex("Stop",
        \\{"session_id":"s","turn_id":"t","transcript_path":null,"cwd":"/w","hook_event_name":"Stop",
        \\ "model":"m","permission_mode":"default","stop_hook_active":false,"last_assistant_message":null}
    );
    try testing.expectEqual(Kind.turn_ended, silent.event);
    try testing.expect(silent.text == null);
}

test "1668: codex Interrupt is a turn that failed because it was stopped" {
    setup();
    defer teardown();
    const ev = try trCodex("Interrupt",
        \\{"session_id":"s","turn_id":"t","transcript_path":null,"cwd":"/w",
        \\ "hook_event_name":"Interrupt","model":"m","permission_mode":"default"}
    );
    try testing.expectEqual(Kind.turn_failed, ev.event);
    try testing.expectEqualStrings("interrupted", ev.detail.?);
}

test "1668: codex PermissionRequest names a shell command, a patch's file and an MCP tool" {
    setup();
    defer teardown();
    const bash = try trCodex("PermissionRequest",
        \\{"session_id":"s","turn_id":"t","transcript_path":null,"cwd":"/w","hook_event_name":"PermissionRequest",
        \\ "model":"m","permission_mode":"default","tool_name":"Bash",
        \\ "tool_input":{"command":"zig build test","description":"run the tests"}}
    );
    try testing.expectEqual(Kind.awaiting_approval, bash.event);
    try testing.expectEqualStrings("Bash", bash.detail.?);
    try testing.expectEqualStrings("zig build test", bash.note.?);
    try testing.expectEqualStrings("zig build test", bash.text.?);
    try testing.expect(bash.input != null);

    const patch = try trCodex("PermissionRequest",
        \\{"session_id":"s","turn_id":"t","transcript_path":null,"cwd":"/w","hook_event_name":"PermissionRequest",
        \\ "model":"m","permission_mode":"default","tool_name":"apply_patch",
        \\ "tool_input":{"command":"*** Begin Patch\n*** Update File: src/a.zig\n@@\n-x\n+y\n*** End Patch"}}
    );
    try testing.expectEqualStrings("apply_patch", patch.detail.?);
    try testing.expectEqualStrings("*** Update File: src/a.zig", patch.note.?);
    try testing.expect(std.mem.startsWith(u8, patch.text.?, "*** Begin Patch"));

    const mcp = try trCodex("PermissionRequest",
        \\{"session_id":"s","turn_id":"t","transcript_path":null,"cwd":"/w","hook_event_name":"PermissionRequest",
        \\ "model":"m","permission_mode":"default","tool_name":"mcp__polter__me","tool_input":{}}
    );
    try testing.expectEqualStrings("mcp__polter__me", mcp.detail.?);
    try testing.expect(mcp.note == null);
    try testing.expectEqualStrings("{}", mcp.input.?);
}

test "1668: codex PreToolUse and PostToolUse start and end a tool; what it lacks is refused" {
    setup();
    defer teardown();
    const pre = try trCodex("PreToolUse",
        \\{"session_id":"s","turn_id":"t","transcript_path":null,"cwd":"/w","hook_event_name":"PreToolUse",
        \\ "model":"m","permission_mode":"default","tool_name":"Bash","tool_input":{"command":"ls"},"tool_use_id":"c1"}
    );
    try testing.expectEqual(Kind.tool_started, pre.event);
    try testing.expectEqualStrings("Bash", pre.detail.?);
    const post = try trCodex("PostToolUse",
        \\{"session_id":"s","turn_id":"t","transcript_path":null,"cwd":"/w","hook_event_name":"PostToolUse",
        \\ "model":"m","permission_mode":"default","tool_name":"Bash","tool_input":{"command":"ls"},
        \\ "tool_response":"a\nb","tool_use_id":"c1"}
    );
    try testing.expectEqual(Kind.turn_resumed, post.event);
    try testing.expectEqualStrings("Bash", post.detail.?);

    // Claude Code's words that Codex never says are not taken from it.
    try testing.expectError(error.UnknownEvent, trCodex("StopFailure",
        \\{"session_id":"s","hook_event_name":"StopFailure","error":"rate_limit"}
    ));
    try testing.expectError(error.UnknownEvent, trCodex("SessionEnd",
        \\{"session_id":"s","transcript_path":null,"cwd":"/w","hook_event_name":"SessionEnd","reason":"exit"}
    ));
    // Without a session, nothing it says can be put anywhere.
    try testing.expectError(error.MissingField, trCodex("Stop",
        \\{"turn_id":"t","hook_event_name":"Stop","last_assistant_message":"x"}
    ));
}

fn trAgy(hook: []const u8, payload: []const u8) Error!Event {
    return translate(test_arena.allocator(), "antigravity", hook, payload);
}

// Antigravity payloads below have the fields its hooks documentation gives
// each event: the common five, and the event's own.

test "1682: antigravity SessionStart, PreInvocation and Stop are a session and a turn" {
    setup();
    defer teardown();
    const started = try trAgy("SessionStart",
        \\{"conversationId":"055a398f-db14-4c5f-abbb-1bf03f8120a7","workspacePaths":["/w"],
        \\ "transcriptPath":"/h/.gemini/t.jsonl","artifactDirectoryPath":"/h/a","modelName":"m"}
    );
    try testing.expectEqual(Kind.session_started, started.event);
    try testing.expectEqualStrings("antigravity", started.cli);
    try testing.expectEqualStrings("055a398f-db14-4c5f-abbb-1bf03f8120a7", started.session_id.?);
    try testing.expectEqualStrings("/h/.gemini/t.jsonl", started.transcript_path.?);

    const turn = try trAgy("PreInvocation",
        \\{"conversationId":"c","workspacePaths":["/w"],"transcriptPath":null,
        \\ "artifactDirectoryPath":"/h/a","modelName":"m","invocationNum":0,"initialNumSteps":0}
    );
    try testing.expectEqual(Kind.turn_started, turn.event);

    const ended = try trAgy("Stop",
        \\{"conversationId":"c","workspacePaths":["/w"],"transcriptPath":null,"artifactDirectoryPath":"/h/a",
        \\ "modelName":"m","executionNum":1,"terminationReason":"NO_TOOL_CALL","fullyIdle":true}
    );
    try testing.expectEqual(Kind.turn_ended, ended.event);
    try testing.expect(!ended.waiting_on_background);
    // No answer on `Stop`: nothing is made up for it.
    try testing.expect(ended.text == null);

    // The other words for a turn that ended as meant to, and the web page's.
    for ([_][]const u8{
        \\{"conversationId":"c","terminationReason":"TERMINAL_STEP_TYPE"}
        ,
        \\{"conversationId":"c","terminationReason":"TERMINAL_CUSTOM_HOOK"}
        ,
        \\{"conversationId":"c","terminationReason":"INJECTED_RESPONSE"}
        ,
        \\{"conversationId":"c","terminationReason":"model_stop"}
        ,
        \\{"conversationId":"c","terminationReason":"NO_TOOL_CALL","error":""}
        ,
    }) |payload| {
        const ev = try trAgy("Stop", payload);
        try testing.expectEqual(Kind.turn_ended, ev.event);
    }

    // Finished, with background work still going: waiting, not done.
    const busy = try trAgy("Stop",
        \\{"conversationId":"c","executionNum":2,"terminationReason":"NO_TOOL_CALL","fullyIdle":false}
    );
    try testing.expectEqual(Kind.turn_ended, busy.event);
    try testing.expect(busy.waiting_on_background);

    // `PostInvocation` is known and not passed on.
    try testing.expectError(error.Ignored, trAgy("PostInvocation",
        \\{"conversationId":"c","invocationNum":0,"initialNumSteps":3}
    ));
}

// Read off agy 1.4.0 (2026-10-18), one prompt that ran one command: each
// payload as a stand-in hook saved it, the paths made neutral.
test "1682: antigravity payloads as agy 1.4.0 sends them" {
    setup();
    defer teardown();
    const started = try trAgy("SessionStart",
        \\{"artifactDirectoryPath":"/h/.gemini/antigravity-cli/brain/23a7d182-b130-49f4-a813-d507d314b125",
        \\ "conversationId":"23a7d182-b130-49f4-a813-d507d314b125","modelName":"gemini-3.8-flash-low",
        \\ "transcriptPath":"/h/.gemini/antigravity-cli/brain/23a7d182-b130-49f4-a813-d507d314b125/.system_generated/logs/transcript_full.jsonl",
        \\ "workspacePaths":["/h/w"]}
    );
    try testing.expectEqual(Kind.session_started, started.event);
    try testing.expectEqualStrings("23a7d182-b130-49f4-a813-d507d314b125", started.session_id.?);

    const tool = try trAgy("PreToolUse",
        \\{"conversationId":"23a7d182-b130-49f4-a813-d507d314b125","modelName":"gemini-3.8-flash-low","stepIdx":2,
        \\ "toolCall":{"args":{"CommandLine":"echo agy-probe","Cwd":"/h/w","WaitMsBeforeAsync":5000,
        \\ "toolAction":"Running echo agy-probe","toolSummary":"Echo agy probe"},"name":"run_command"},
        \\ "workspacePaths":["/h/w"]}
    );
    try testing.expectEqual(Kind.tool_started, tool.event);
    try testing.expectEqualStrings("run_command", tool.detail.?);

    // `error` is there and empty when the tool worked.
    const done = try trAgy("PostToolUse",
        \\{"conversationId":"23a7d182-b130-49f4-a813-d507d314b125","error":"","stepIdx":2,
        \\ "toolCall":{"args":{"CommandLine":"echo agy-probe"},"name":"run_command"},"workspacePaths":["/h/w"]}
    );
    try testing.expectEqual(Kind.turn_resumed, done.event);

    const ended = try trAgy("Stop",
        \\{"conversationId":"23a7d182-b130-49f4-a813-d507d314b125","error":"","executionNum":0,"fullyIdle":true,
        \\ "modelName":"gemini-3.8-flash-low","terminationReason":"NO_TOOL_CALL","workspacePaths":["/h/w"]}
    );
    try testing.expectEqual(Kind.turn_ended, ended.event);
    try testing.expect(!ended.waiting_on_background);
    try testing.expect(ended.detail == null);
}

// Four steps as agy 1.4.0 wrote them for one prompt that ran one command,
// shortened; the last is the answer.
const agy_transcript =
    \\{"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>\nRun echo agy-probe, then say done.\n</USER_REQUEST>"}
    \\{"step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "output_tokens": 68, "tool_calls": [{"name": "run_command", "args": {"CommandLine": "echo agy-probe"}}]}
    \\{"step_index": 2, "source": "MODEL", "type": "GENERIC", "status": "DONE", "content": "The command exited with code 0.\nOutput:\nagy-probe\r\n"}
    \\{"step_index": 3, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "output_tokens": 1, "content": "done"}
    \\
;

test "1682: an antigravity answer is the last model response after the last prompt" {
    setup();
    defer teardown();
    const a = test_arena.allocator();
    try testing.expectEqualStrings("done", agyAnswer(a, agy_transcript, true).?);

    // A step that only called a tool says nothing: the one before it, if
    // any, is not taken for the answer.
    const tool_only = agy_transcript[0..std.mem.indexOf(u8, agy_transcript, "{\"step_index\": 2").?];
    try testing.expect(agyAnswer(a, tool_only, true) == null);

    // A new prompt with no answer yet: not the last turn's answer.
    const next = agy_transcript ++
        \\{"step_index": 4, "source": "USER_EXPLICIT", "type": "USER_INPUT", "content": "and again"}
        \\
    ;
    try testing.expect(agyAnswer(a, next, true) == null);

    // A tail cut mid-line: its first line is not read, the rest is.
    const cut = agy_transcript[20..];
    try testing.expectEqualStrings("done", agyAnswer(a, cut, false).?);
    const only_cut = agy_transcript[std.mem.lastIndexOf(u8, agy_transcript, "\"content\": \"done\"").?..];
    try testing.expect(agyAnswer(a, only_cut, false) == null);

    // A line that does not parse is passed over, not taken as the end.
    const torn = agy_transcript ++ "{\"step_index\": 4, \"sou\n";
    try testing.expectEqualStrings("done", agyAnswer(a, torn, true).?);
    try testing.expect(agyAnswer(a, "", true) == null);
}

test "1682: antigravity Stop for an error, a cancel or a limit is a failed turn" {
    setup();
    defer teardown();
    const err = try trAgy("Stop",
        \\{"conversationId":"c","executionNum":1,"terminationReason":"ERROR",
        \\ "error":"429 RESOURCE_EXHAUSTED\nquota","fullyIdle":true}
    );
    try testing.expectEqual(Kind.turn_failed, err.event);
    try testing.expectEqualStrings("error", err.detail.?);
    try testing.expectEqualStrings("429 RESOURCE_EXHAUSTED quota", err.note.?);
    try testing.expect(!err.waiting_on_background);

    // The web page's word for it.
    const lower = try trAgy("Stop",
        \\{"conversationId":"c","terminationReason":"error"}
    );
    try testing.expectEqual(Kind.turn_failed, lower.event);
    try testing.expectEqualStrings("error", lower.detail.?);

    // Stopped by the person: Codex's `Interrupt`, in the same word.
    const cancel = try trAgy("Stop",
        \\{"conversationId":"c","terminationReason":"USER_CANCELED","fullyIdle":false}
    );
    try testing.expectEqual(Kind.turn_failed, cancel.event);
    try testing.expectEqualStrings("interrupted", cancel.detail.?);
    try testing.expect(!cancel.waiting_on_background);

    const steps = try trAgy("Stop",
        \\{"conversationId":"c","executionNum":1,"terminationReason":"MAX_INVOCATIONS","fullyIdle":true}
    );
    try testing.expectEqual(Kind.turn_failed, steps.event);
    try testing.expectEqualStrings("MAX_INVOCATIONS", steps.detail.?);
    try testing.expect(steps.note == null);

    // An error of a shape nobody documented is still an error.
    const odd = try trAgy("Stop",
        \\{"conversationId":"c","terminationReason":"NO_TOOL_CALL","error":{"code":7}}
    );
    try testing.expectEqual(Kind.turn_failed, odd.event);
    try testing.expectEqualStrings("{\"code\":7}", odd.note.?);
    try testing.expectEqualStrings("error", odd.detail.?);

    try testing.expectError(error.MissingField, trAgy("Stop",
        \\{"conversationId":"c","terminationReason":"NO_TOOL_CALL","fullyIdle":"no"}
    ));
}

test "1682: antigravity PreToolUse and PostToolUse start and end a tool; what it lacks is refused" {
    setup();
    defer teardown();
    const pre = try trAgy("PreToolUse",
        \\{"conversationId":"c","toolCall":{"name":"run_command","args":{"CommandLine":"ls"}},"stepIdx":3}
    );
    try testing.expectEqual(Kind.tool_started, pre.event);
    try testing.expectEqualStrings("run_command", pre.detail.?);
    // Nothing of what the tool was asked to do is carried.
    try testing.expect(pre.note == null);
    try testing.expect(pre.input == null);

    const post = try trAgy("PostToolUse",
        \\{"conversationId":"c","toolCall":{"name":"run_command","args":{}},"stepIdx":3,"error":"exit 1"}
    );
    try testing.expectEqual(Kind.turn_resumed, post.event);
    try testing.expectEqualStrings("run_command", post.detail.?);

    try testing.expectError(error.MissingField, trAgy("PreToolUse",
        \\{"conversationId":"c","stepIdx":3}
    ));
    try testing.expectError(error.MissingField, trAgy("PostToolUse",
        \\{"conversationId":"c","toolCall":"run_command"}
    ));
    // Without a conversation, nothing it says can be put anywhere -- and
    // Claude Code's `session_id` is not taken for one.
    try testing.expectError(error.MissingField, trAgy("Stop",
        \\{"session_id":"s","terminationReason":"model_stop"}
    ));
    // The words other CLIs say and this one does not are not taken from it.
    try testing.expectError(error.UnknownEvent, trAgy("UserPromptSubmit",
        \\{"conversationId":"c"}
    ));
    try testing.expectError(error.UnknownEvent, trAgy("PermissionRequest",
        \\{"conversationId":"c","tool_name":"Bash","tool_input":{}}
    ));
}

test "a payload missing a field the table needs is refused, not guessed at" {
    setup();
    defer teardown();
    // No session_id: every event needs one.
    try testing.expectError(error.MissingField, tr("SessionStart",
        \\{"hook_event_name":"SessionStart","source":"startup"}
    ));
    // StopFailure without its error type.
    try testing.expectError(error.MissingField, tr("StopFailure",
        \\{"session_id":"s","hook_event_name":"StopFailure","error_details":"x"}
    ));
    // PermissionRequest without the tool.
    try testing.expectError(error.MissingField, tr("PermissionRequest",
        \\{"session_id":"s","hook_event_name":"PermissionRequest","tool_input":{}}
    ));
    // A field of the wrong shape counts as missing.
    try testing.expectError(error.MissingField, tr("Stop",
        \\{"session_id":"s","hook_event_name":"Stop","background_tasks":"yes"}
    ));
}

test "not JSON, an unknown hook, a mismatched hook name and an unknown CLI are all refused" {
    setup();
    defer teardown();
    try testing.expectError(error.NotJson, tr("Stop", "not json"));
    try testing.expectError(error.NotJson, tr("Stop", "[1,2]"));
    try testing.expectError(error.UnknownEvent, tr("SubagentStart",
        \\{"session_id":"s","hook_event_name":"SubagentStart"}
    ));
    try testing.expectError(error.UnknownEvent, tr("Stop",
        \\{"session_id":"s","hook_event_name":"SessionStart"}
    ));
    try testing.expectError(error.UnknownCli, translate(
        test_arena.allocator(),
        "gemini",
        "Stop",
        "{}",
    ));
}

test "prefixChars counts characters, not bytes" {
    try testing.expectEqualStrings("ab", prefixChars("abc", 2));
    try testing.expectEqualStrings("中文", prefixChars("中文字", 2));
    try testing.expectEqualStrings("", prefixChars("", 5));
}

test "claude-code Notification: a dialog's question is carried whole, an idle prompt's boilerplate is not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Longer than the summary and than the 160 bytes the bus keeps of a note.
    var question: std.ArrayListUnmanaged(u8) = .empty;
    for (0..40) |_| try question.appendSlice(a, "发票编号要按租户分开吗？");
    const payload = try std.fmt.allocPrint(a,
        \\{{"session_id":"s","hook_event_name":"Notification","message":"{s}","notification_type":"elicitation_dialog"}}
    , .{question.items});
    const ev = try translate(a, "claude-code", "Notification", payload);
    try testing.expectEqual(Kind.awaiting_input, ev.event);
    try testing.expect(ev.text != null);
    try testing.expect(ev.note != null);
    try testing.expectEqualStrings(question.items, ev.text.?);
    try testing.expectEqual(@as(u64, question.items.len), ev.text_bytes);
    try testing.expect(ev.note.?.len < question.items.len);
    try testing.expect(std.mem.startsWith(u8, question.items, ev.note.?));

    const idle = try translate(a, "claude-code", "Notification",
        \\{"session_id":"s","hook_event_name":"Notification","message":"Claude is waiting for your input",
        \\ "notification_type":"idle_prompt"}
    );
    try testing.expectEqual(Kind.awaiting_input, idle.event);
    try testing.expect(idle.note == null);
    try testing.expect(idle.text == null);
}

test "cutBytes never ends inside a character" {
    try testing.expectEqualStrings("中", cutBytes("中文", 4));
    try testing.expectEqualStrings("中文", cutBytes("中文", 6));
    try testing.expectEqualStrings("", cutBytes("中", 2));
}

fn trOpencode(hook: []const u8, payload: []const u8) Error!Event {
    return translate(test_arena.allocator(), "opencode", hook, payload);
}

fn trOpencodeV2(hook: []const u8, payload: []const u8) Error!Event {
    return translate(test_arena.allocator(), "opencode-v2", hook, payload);
}

/// Every field of two events **but `cli`**, compared. One `expect` per field
/// so that a failure names the one that differs rather than "these are not
/// equal". `cli` is out because it is the one field the two keys are meant
/// to write differently; the cell that uses this checks it itself.
fn expectSameEvent(a: Event, b: Event) !void {
    try testing.expectEqual(a.event, b.event);
    try testing.expectEqualStrings(a.session_id orelse "", b.session_id orelse "");
    try testing.expectEqualStrings(a.agent_id orelse "", b.agent_id orelse "");
    try testing.expectEqualStrings(a.transcript_path orelse "", b.transcript_path orelse "");
    try testing.expectEqualStrings(a.detail orelse "", b.detail orelse "");
    try testing.expectEqualStrings(a.note orelse "", b.note orelse "");
    try testing.expectEqualStrings(a.text orelse "", b.text orelse "");
    try testing.expectEqual(a.text_bytes, b.text_bytes);
    try testing.expectEqualStrings(a.input orelse "", b.input orelse "");
    try testing.expectEqual(a.input_bytes, b.input_bytes);
    try testing.expectEqual(a.waiting_on_background, b.waiting_on_background);
    try testing.expectEqual(a.context_used, b.context_used);
}

/// The payloads one translation is held against, one per shape the opencode
/// table knows: what a v2 session hands `+hook`, read off opencode 2.0.32
/// (task 1806) with the long fields shortened.
const opencode_v2_payloads = [_]struct { hook: []const u8, payload: []const u8 }{
    .{ .hook = "session.created", .payload =
    \\{"type":"session.created","data":{"sessionID":"ses_ead83725affepDt7NFPUnmg2lK","slug":"swift-panda",
    \\ "agent":"build","model":{"id":"m","providerID":"fake"},"version":"2.0.32"},"polter":{}}
    },
    .{ .hook = "session.execution.started", .payload =
    \\{"type":"session.execution.started","data":{"sessionID":"ses_ead83725affepDt7NFPUnmg2lK"},"polter":{}}
    },
    .{ .hook = "session.execution.succeeded", .payload =
    \\{"type":"session.execution.succeeded","data":{"sessionID":"ses_ead83725affepDt7NFPUnmg2lK"},
    \\ "polter":{"answer":"pong from the stand-in model"}}
    },
    .{ .hook = "session.retry.scheduled", .payload =
    \\{"type":"session.retry.scheduled","data":{"sessionID":"ses_ead83725affepDt7NFPUnmg2lK","attempt":2,
    \\ "error":{"type":"provider.rate-limit","message":"probe 429","status":429}},"polter":{}}
    },
    .{ .hook = "permission.asked", .payload =
    \\{"type":"permission.asked","data":{"id":"per_1","sessionID":"ses_ead83725affepDt7NFPUnmg2lK",
    \\ "action":"shell","resources":["echo oc-probe"]},"polter":{}}
    },
    .{ .hook = "permission.asked", .payload =
    \\{"type":"permission.asked","data":{"id":"per_2","sessionID":"ses_child","action":"edit",
    \\ "resources":["src/a.zig"]},"polter":{"child":true}}
    },
    .{ .hook = "permission.replied", .payload =
    \\{"type":"permission.replied","data":{"sessionID":"s","requestID":"per_1","reply":"once"},"polter":{}}
    },
    .{ .hook = "tool.execute.before", .payload =
    \\{"type":"tool.execute.before","data":{"sessionID":"s","tool":"shell","id":"call_1"},"polter":{}}
    },
    .{ .hook = "session.execution.failed", .payload =
    \\{"type":"session.execution.failed","data":{"sessionID":"s","error":{"type":"provider.invalid-request",
    \\ "message":"probe 400","status":400}},"polter":{}}
    },
    .{ .hook = "session.execution.interrupted", .payload =
    \\{"type":"session.execution.interrupted","data":{"sessionID":"s","reason":"user"},"polter":{}}
    },
};

test "2237: an event that comes in as opencode-v2 translates exactly as it did as opencode" {
    setup();
    defer teardown();
    // **`opencode-v2` is the second plugin's key** (task 2237). A session it
    // starts reports that key -- the plugin is what runs `+hook`, and which
    // plugin started a session is the whole reason the two are separate --
    // so this is a payload path that really happens, not a hypothetical. The
    // two translations have to be the same event: the same state, the same
    // session, the same words.
    for (opencode_v2_payloads) |c| {
        const as_v1 = try trOpencode(c.hook, c.payload);
        const as_v2 = try trOpencodeV2(c.hook, c.payload);
        expectSameEvent(as_v1, as_v2) catch |err| {
            std.debug.print("payload for {s} translated differently\n", .{c.hook});
            return err;
        };
        // The one field that must **not** be the same: which CLI said it.
        // Kept apart on purpose -- `Event.cli` is what a supervisor sees,
        // and "this came through the 2.x plugin" is worth seeing.
        try testing.expectEqualStrings("opencode", as_v1.cli);
        try testing.expectEqualStrings("opencode-v2", as_v2.cli);
    }

    // And a key neither plugin has is still unknown: this is a table for
    // opencode's two plugins, not a prefix match.
    try testing.expect(!isOpencode("opencode-v3"));
    try testing.expect(!isOpencode(""));
    try testing.expect(isOpencode("opencode"));
    try testing.expect(isOpencode("opencode-v2"));
    try testing.expectError(error.UnknownCli, translate(test_arena.allocator(), "opencode-v3", "session.created", opencode_v2_payloads[0].payload));
}

// opencode payloads below are what `plugins/opencode/polter-hooks/` handed a
// stand-in `+hook` from opencode 2.0.32, its TUI driven in a pty against a
// stand-in model (task 1806), with long fields shortened.

test "1806: opencode session.created, a turn's start and its end are a session and a turn, with the answer" {
    setup();
    defer teardown();
    const started = try trOpencode("session.created",
        \\{"type":"session.created","data":{"sessionID":"ses_ead83725affepDt7NFPUnmg2lK",
        \\ "projectID":"7a113d10a0dcde86f91713c9282e425f3d5d0b7d","location":{"directory":"/w"},"subpath":"",
        \\ "slug":"swift-panda","agent":"build","model":{"id":"m","providerID":"fake"},"version":"2.0.32"},"polter":{}}
    );
    try testing.expectEqual(Kind.session_started, started.event);
    try testing.expectEqualStrings("opencode", started.cli);
    try testing.expectEqualStrings("ses_ead83725affepDt7NFPUnmg2lK", started.session_id.?);
    try testing.expect(started.agent_id == null);

    const turn = try trOpencode("session.execution.started",
        \\{"type":"session.execution.started","data":{"sessionID":"ses_ead83725affepDt7NFPUnmg2lK"},"polter":{}}
    );
    try testing.expectEqual(Kind.turn_started, turn.event);

    const ended = try trOpencode("session.execution.succeeded",
        \\{"type":"session.execution.succeeded","data":{"sessionID":"ses_ead83725affepDt7NFPUnmg2lK"},
        \\ "polter":{"answer":"pong from the stand-in model"}}
    );
    try testing.expectEqual(Kind.turn_ended, ended.event);
    try testing.expectEqualStrings("pong from the stand-in model", ended.text.?);
    try testing.expectEqual(@as(u64, 28), ended.text_bytes);
    try testing.expect(!ended.waiting_on_background);

    // A turn that said no text -- only a tool, say -- ends all the same.
    const quiet = try trOpencode("session.execution.succeeded",
        \\{"type":"session.execution.succeeded","data":{"sessionID":"s"},"polter":{"answer":null}}
    );
    try testing.expectEqual(Kind.turn_ended, quiet.event);
    try testing.expect(quiet.text == null);
}

test "1806: an opencode end needs what the plugin adds, and a name has to be the event it was handed" {
    setup();
    defer teardown();
    try testing.expectError(error.MissingField, trOpencode("session.execution.succeeded",
        \\{"type":"session.execution.succeeded","data":{"sessionID":"s"}}
    ));
    try testing.expectError(error.UnknownEvent, trOpencode("session.execution.succeeded",
        \\{"type":"session.execution.failed","data":{"sessionID":"s","error":{"type":"unknown"}},"polter":{}}
    ));
    // 1.x's names, and its `properties`, are not 2.0's.
    try testing.expectError(error.UnknownEvent, trOpencode("session.idle",
        \\{"type":"session.idle","data":{"sessionID":"s"},"polter":{}}
    ));
    try testing.expectError(error.MissingField, trOpencode("chat.message",
        \\{"type":"chat.message","properties":{"sessionID":"s"},"polter":{}}
    ));
    try testing.expectError(error.UnknownEvent, trOpencode("session.updated",
        \\{"type":"session.updated","data":{"sessionID":"s"},"polter":{}}
    ));
    try testing.expectError(error.MissingField, trOpencode("session.execution.started",
        \\{"type":"session.execution.started","data":{},"polter":{}}
    ));
}

test "1806: opencode retrying an API error is its own state, with the provider's words and the attempt" {
    setup();
    defer teardown();
    const ev = try trOpencode("session.retry.scheduled",
        \\{"type":"session.retry.scheduled","data":{"sessionID":"ses_ead83725affepDt7NFPUnmg2lK",
        \\ "assistantMessageID":"msg_1527d1af4001nupALcUkxZTSjT","attempt":2,"at":1792385295423,
        \\ "error":{"type":"provider.rate-limit","message":"probe 429","status":429,
        \\ "response":{"body":"{\"error\": {\"message\": \"probe 429\"}}"}}},"polter":{}}
    );
    try testing.expectEqual(Kind.turn_retrying, ev.event);
    try testing.expectEqualStrings("probe 429", ev.detail.?);
    try testing.expectEqualStrings("attempt 2", ev.note.?);
    try testing.expectEqualStrings("ses_ead83725affepDt7NFPUnmg2lK", ev.session_id.?);
}

test "1806: opencode errors in Claude Code's words where there is one, and a stop is interrupted" {
    setup();
    defer teardown();
    const bad = try trOpencode("session.execution.failed",
        \\{"type":"session.execution.failed","data":{"sessionID":"s","error":{"type":"provider.invalid-request",
        \\ "message":"probe 400","status":400,"response":{"body":"{\"error\": {\"message\": \"probe 400\"}}"}}},
        \\ "polter":{}}
    );
    try testing.expectEqual(Kind.turn_failed, bad.event);
    try testing.expectEqualStrings("invalid_request", bad.detail.?);
    try testing.expectEqualStrings("probe 400", bad.note.?);

    const limit = try trOpencode("session.execution.failed",
        \\{"type":"session.execution.failed","data":{"sessionID":"s","error":{"type":"provider.rate-limit",
        \\ "message":"Too Many Requests","status":429}},"polter":{}}
    );
    try testing.expectEqualStrings("rate_limit", limit.detail.?);

    const auth = try trOpencode("session.execution.failed",
        \\{"type":"session.execution.failed","data":{"sessionID":"s","error":{"type":"provider.auth","message":"no key"}},
        \\ "polter":{}}
    );
    try testing.expectEqualStrings("authentication_failed", auth.detail.?);

    // A type this table does not know is said as opencode said it.
    const other = try trOpencode("session.execution.failed",
        \\{"type":"session.execution.failed","data":{"sessionID":"s","error":{"type":"tool.execution","message":"x"}},
        \\ "polter":{}}
    );
    try testing.expectEqualStrings("tool.execution", other.detail.?);

    const stopped = try trOpencode("session.execution.interrupted",
        \\{"type":"session.execution.interrupted","data":{"sessionID":"ses_ead83725affepDt7NFPUnmg2lK","reason":"user"},
        \\ "polter":{}}
    );
    try testing.expectEqual(Kind.turn_failed, stopped.event);
    try testing.expectEqualStrings("interrupted", stopped.detail.?);
    try testing.expectEqualStrings("user", stopped.note.?);
}

test "1806: an opencode permission is an approval naming what it asks about, and its reply resumes" {
    setup();
    defer teardown();
    const asked = try trOpencode("permission.asked",
        \\{"type":"permission.asked","data":{"id":"per_1527c9b3d00120zHmEFRSecYM6",
        \\ "sessionID":"ses_ead83725affepDt7NFPUnmg2lK","action":"shell","resources":["echo oc-probe"],
        \\ "save":["echo *"],"source":{"type":"tool","messageID":"msg_1527c9b27001l3W19ZILLTbae2","id":"call_1"}},
        \\ "polter":{}}
    );
    try testing.expectEqual(Kind.awaiting_approval, asked.event);
    try testing.expectEqualStrings("shell", asked.detail.?);
    try testing.expectEqualStrings("echo oc-probe", asked.note.?);
    try testing.expectEqualStrings("echo oc-probe", asked.text.?);
    try testing.expect(std.mem.indexOf(u8, asked.input.?, "\"resources\":[\"echo oc-probe\"]") != null);
    try testing.expectEqual(@as(u64, asked.input.?.len), asked.input_bytes);
    try testing.expect(asked.agent_id == null);

    const replied = try trOpencode("permission.replied",
        \\{"type":"permission.replied","data":{"sessionID":"ses_ead83725affepDt7NFPUnmg2lK",
        \\ "requestID":"per_1527c9b3d00120zHmEFRSecYM6","reply":"once"},"polter":{}}
    );
    try testing.expectEqual(Kind.turn_resumed, replied.event);

    const before = try trOpencode("tool.execute.before",
        \\{"type":"tool.execute.before","data":{"sessionID":"s","tool":"shell","id":"call_1"},"polter":{}}
    );
    try testing.expectEqual(Kind.tool_started, before.event);
    try testing.expectEqualStrings("shell", before.detail.?);
    const after = try trOpencode("tool.execute.after",
        \\{"type":"tool.execute.after","data":{"sessionID":"s","tool":"shell","id":"call_1"},"polter":{}}
    );
    try testing.expectEqual(Kind.turn_resumed, after.event);
    try testing.expectEqualStrings("shell", after.detail.?);
}

test "1806: a subagent's opencode permission is said as that agent, and leaves the session alone" {
    setup();
    defer teardown();
    const asked = try trOpencode("permission.asked",
        \\{"type":"permission.asked","data":{"id":"per_1","sessionID":"ses_child","action":"edit",
        \\ "resources":["src/a.zig","src/b.zig"]},"polter":{"child":true}}
    );
    try testing.expectEqualStrings("ses_child", asked.agent_id.?);
    try testing.expect(asked.session_id == null);
    try testing.expectEqualStrings("src/a.zig src/b.zig", asked.note.?);
    try testing.expectEqualStrings("src/a.zig\nsrc/b.zig", asked.text.?);
    const replied = try trOpencode("permission.replied",
        \\{"type":"permission.replied","data":{"sessionID":"ses_child","requestID":"per_1","reply":"reject"},
        \\ "polter":{"child":true}}
    );
    try testing.expectEqualStrings("ses_child", replied.agent_id.?);
}

test "1806: an opencode question is the agent waiting on an answer, with the question, and its reply resumes" {
    setup();
    defer teardown();
    const ev = try trOpencode("form.created",
        \\{"type":"form.created","data":{"form":{"id":"frm_1527cb5170016AHbNsYTpSWnX1",
        \\ "sessionID":"ses_ead83725affepDt7NFPUnmg2lK","title":"Questions",
        \\ "metadata":{"kind":"question","tool":{"messageID":"msg_1527cb508001Kx3jKE2AJCO520","id":"call_question"}},
        \\ "fields":[{"key":"q0","title":"Colour","description":"Which colour probe?","type":"string",
        \\ "options":[{"value":"Red","label":"Red","description":"r"},{"value":"Blue","label":"Blue","description":"b"}],
        \\ "custom":true}]}},"polter":{}}
    );
    try testing.expectEqual(Kind.awaiting_input, ev.event);
    try testing.expectEqualStrings("question", ev.detail.?);
    try testing.expectEqualStrings("Which colour probe?", ev.note.?);
    try testing.expectEqualStrings("ses_ead83725affepDt7NFPUnmg2lK", ev.session_id.?);

    const replied = try trOpencode("form.replied",
        \\{"type":"form.replied","data":{"id":"frm_1527cb5170016AHbNsYTpSWnX1",
        \\ "sessionID":"ses_ead83725affepDt7NFPUnmg2lK","answer":{"q0":"Red"}},"polter":{}}
    );
    try testing.expectEqual(Kind.turn_resumed, replied.event);
    const cancelled = try trOpencode("form.cancelled",
        \\{"type":"form.cancelled","data":{"id":"frm_1","sessionID":"s"},"polter":{}}
    );
    try testing.expectEqual(Kind.turn_resumed, cancelled.event);
}
