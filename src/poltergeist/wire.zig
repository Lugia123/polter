//! JSON framing between the polter sidecar and Ghostty.
//!
//! One JSON object per line in each direction. Line framing rather than a
//! length prefix so the socket can be driven by hand with `nc` while
//! developing, which matters for something that otherwise only ever runs
//! with two agents and a terminal attached.
//!
//! Pure: bytes in, values out. See `dev-docs/poltergeist/mcp.md`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const AgentEvent = @import("agent_event.zig");
const Bus = @import("Bus.zig");
const Chat = @import("Chat.zig");
const Plugin = @import("Plugin.zig");
const rpc = @import("rpc.zig");
const Projects = @import("Projects.zig");
const ledger = @import("ledger.zig");

pub const ParseError = error{
    /// The bytes are not a JSON object.
    Malformed,

    /// No `method`, or one this build does not know.
    UnknownMethod,

    /// A required parameter is missing or the wrong shape.
    BadParams,
} || Allocator.Error;

/// A request plus the arena owning any strings inside it.
pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    value: rpc.Request,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
    }
};

/// Read one request.
///
/// Terminal ids arrive either as a JSON number or as the `0x…` string the
/// host puts in `GHOSTTY_SURFACE_ID` (`src/Surface.zig`). Accepting both
/// matters: an agent reads that variable as text, and making it convert
/// first would turn every call site into a place to get it wrong.
pub fn parseRequest(alloc: Allocator, bytes: []const u8) ParseError!Parsed {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    errdefer arena.deinit();
    // The parse has to happen before the struct is built: Zig evaluates
    // fields in order, so copying the arena first would copy it empty and
    // every allocation would be lost with the local.
    const value = try parseRequestLeaky(arena.allocator(), bytes);
    return .{ .arena = arena, .value = value };
}

/// Same, but allocating from a caller-owned arena.
///
/// Used where the request must outlive the function that read it -- the
/// server hands it to another thread, and strings inside it have to stay
/// valid until that thread is finished with them.
pub fn parseRequestLeaky(aa: Allocator, bytes: []const u8) ParseError!rpc.Request {
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        aa,
        bytes,
        .{},
    ) catch return error.Malformed;

    const obj = switch (parsed) {
        .object => |o| o,
        else => return error.Malformed,
    };

    const method_val = obj.get("method") orelse return error.UnknownMethod;
    const method_name = switch (method_val) {
        .string => |s| s,
        else => return error.UnknownMethod,
    };

    const method = std.meta.stringToEnum(rpc.Method, method_name) orelse
        return error.UnknownMethod;

    // A parameter this method does not know is a mistake, and silence turns
    // it into a different call. `set_watch` was asked to let a terminal go
    // with the key spelled `watching`; the key was dropped, `watch` fell to
    // a default of true, and the reply said `ok` while the terminal was
    // taken hold of instead. **The caller had no way to find out.**
    //
    // The permitted names come from the payload struct at compile time
    // rather than a list kept beside it, because a list is wrong the first
    // time a field is added and wrong silently -- the same reason the action
    // catalogue is generated rather than typed out.
    try rejectUnknownParams(method, obj.get("params") orelse .null);

    const params: ?std.json.ObjectMap = switch (obj.get("params") orelse .null) {
        .object => |o| o,
        .null => null,
        else => return error.BadParams,
    };

    const value: rpc.Request = switch (method) {
        .me => .me,
        .web_status => .web_status,
        .web_diagnose => .web_diagnose,
        .domSummary => .domSummary,
        .web_debug => attach: {
            const fields = params orelse return error.BadParams;
            break :attach .{ .web_debug = @import("WebAttach.zig").Request.parse(
                fields.get("action"),
                fields.get("args"),
            ) orelse return error.BadParams };
        },
        .persona_face => .persona_face,
        .terminal_capabilities => .{ .terminal_capabilities = .{
            .id = try requireId(params),
        } },
        .persona_slot => .{ .persona_slot = .{
            .slot = try requireString(aa, params, "slot"),
        } },
        .persona_wait => .{ .persona_wait = .{
            .slot = try requireString(aa, params, "slot"),
            .epoch = try optionalU64(params, "epoch", 0),
        } },
        .terminal_list => .terminal_list,
        .notices => .notices,
        .session_recall => .session_recall,
        .session_file => .session_file,

        .notify_user => .{
            .notify_user = .{
                .reason = try requireString(aa, params, "reason"),
                .title = try requireString(aa, params, "title"),
                .body = (try optionalString(aa, params, "body")) orelse "",
                // Optional: a notice can be about the arrangement as a whole
                // rather than about one terminal.
                .id = requireId(params) catch 0,
            },
        },
        .group_members => .{ .group_members = .{
            .group = try requireString(aa, params, "group"),
        } },

        .group_set_brief => .{ .group_set_brief = .{
            .group = try requireString(aa, params, "group"),
            .text = try requireString(aa, params, "text"),
        } },

        .group_project => .{
            .group_project = .{
                .group = try requireString(aa, params, "group"),
                // One of two words, and nothing is read into any other: a
                // guess here ties a group to a project or unties it.
                .action = std.meta.stringToEnum(
                    rpc.ProjectAction,
                    try requireString(aa, params, "action"),
                ) orelse return error.BadParams,
            },
        },

        .agent_event => .{ .agent_event = try parseAgentEvent(aa, params) },
        .hook_context => .{
            .hook_context = .{
                // One of two words; a third is a mistake, not one of them.
                .moment = std.meta.stringToEnum(
                    rpc.HookMoment,
                    try requireString(aa, params, "moment"),
                ) orelse return error.BadParams,
            },
        },
        .file_guard => .{ .file_guard = .{ .path = try requireString(aa, params, "path") } },
        .files_open => .{
            .files_open = .{
                .workdir_id = try requireString(aa, params, "workdir_id"),
                .path = try requireString(aa, params, "path"),
                // Nothing is read beyond the file unless the host says so.
                .scope = std.meta.stringToEnum(
                    rpc.files.Access.Scope,
                    (try optionalString(aa, params, "scope")) orelse "file",
                ) orelse return error.BadParams,
                // A person's choice, when they made one (task 2758). Absent
                // and `""` are both "nobody chose" -- `previewFor` reads the
                // empty string that way, and a form field left blank must not
                // refuse the file.
                .preferred = try optionalString(aa, params, "preferred"),
            },
        },
        .files_resolve => .{ .files_resolve = .{
            .token = try requireString(aa, params, "token"),
            .rel = (try optionalString(aa, params, "rel")) orelse "",
        } },
        .files_list => .{ .files_list = .{
            .token = try requireString(aa, params, "token"),
            .rel = (try optionalString(aa, params, "rel")) orelse "",
        } },
        .files_propose => .{ .files_propose = .{
            .token = try requireString(aa, params, "token"),
            .full_text = try requireString(aa, params, "full_text"),
            .base_version = try requireString(aa, params, "base_version"),
        } },
        .files_commit => .{ .files_commit = .{
            .proposal_id = try requireString(aa, params, "proposal_id"),
            .choices = try parseChoices(aa, params),
            .restore_gone = optionalBool(params, "restore_gone", false),
        } },
        .files_close => .{ .files_close = .{ .token = try requireString(aa, params, "token") } },
        .terminal_turn => .{ .terminal_turn = .{ .id = try requireId(params) } },

        .terminal_read => .{ .terminal_read = .{
            .id = try requireId(params),
            .lines = try optionalU16(params, "lines", 0),
        } },

        .terminal_highlight => .{
            .terminal_highlight = .{
                .id = try requireId(params),
                // Out of range is the dispatcher's to refuse by name
                // (`BadSeconds`), so a number too big for the field is kept too
                // big rather than wrapped into one that is allowed.
                .seconds = std.math.cast(u32, try optionalU64(params, "seconds", rpc.highlight_seconds_default)) orelse std.math.maxInt(u32),
                .label = try optionalString(aa, params, "label"),
            },
        },

        .terminal_send => .{ .terminal_send = .{
            .id = try requireId(params),
            .text = try requireString(aa, params, "text"),
            .submit = optionalBool(params, "submit", true),
        } },

        .clock_out => .{ .clock_out = .{
            .id = try requireId(params),
            .reason = (try optionalString(aa, params, "reason")) orelse "",
        } },

        .clock_in => .{ .clock_in = .{ .id = try requireId(params) } },

        .set_quiescence_threshold => sq: {
            const ms = try optionalMaybeU64(params, "ms");
            const calls = try callsThreshold(params);
            // Asking for neither changes nothing, and answering `ok` to it
            // would say something had (#62).
            if (ms == null and calls == .keep) return error.BadParams;
            break :sq .{ .set_quiescence_threshold = .{
                .id = try requireId(params),
                .ms = ms,
                .no_tool_call_ms = calls,
            } };
        },

        .terminal_limits => .{
            .terminal_limits = .{
                .id = try requireId(params),
                // Required: clearing is `{}`, said, never a parameter forgotten.
                .limits = switch (limitsParam(params)) {
                    .absent => return error.BadParams,
                    else => |l| l,
                },
            },
        },

        .set_watch => .{
            .set_watch = .{
                .id = try requireId(params),
                // No default. The type says this field is required, and the
                // two directions are not equally consequential: a call that
                // failed to say which one it meant used to take hold of a
                // terminal, which is the harder half to undo.
                .watch = try requireBool(params, "watch"),
            },
        },

        .skill_read => .{ .skill_read = .{
            .name = try requireString(aa, params, "name"),
        } },

        .group_create => .{ .group_create = .{
            .group = try requireString(aa, params, "group"),
        } },

        .group_destroy => .{ .group_destroy = .{
            .group = try requireString(aa, params, "group"),
        } },

        .group_rename => .{ .group_rename = .{
            .group = try requireString(aa, params, "group"),
            .to = try requireString(aa, params, "to"),
        } },

        .group_add => .{ .group_add = .{
            .group = try requireString(aa, params, "group"),
            .id = try requireId(params),
            .history = try optionalHistory(params),
        } },

        .group_remove => .{ .group_remove = .{
            .group = try requireString(aa, params, "group"),
            .id = try requireId(params),
        } },

        .group_compact => .{ .group_compact = .{
            .group = try requireString(aa, params, "group"),
            .through = try requireU64(params, "through"),
            .summary = try requireString(aa, params, "summary"),
            .task = try optionalU64(params, "task", 0),
        } },

        .group_list => .{ .group_list = .{
            .group = try optionalString(aa, params, "group"),
        } },

        .group_post => .{ .group_post = .{
            .group = try requireString(aa, params, "group"),
            .text = try requireString(aa, params, "text"),
            .mention = try optionalIds(aa, params, "mention"),
            .task = try optionalMaybeU64(params, "task"),
        } },

        .group_read => .{ .group_read = .{
            .group = try requireString(aa, params, "group"),
            .since = try optionalMaybeU64(params, "since"),
        } },

        .stand_down => .stand_down,
        .become_supervisor => .become_supervisor,
        .terminal_actions => .terminal_actions,
        .terminal_keys => .terminal_keys,

        .config_get => .{ .config_get = .{
            .key = (try optionalString(aa, params, "key")) orelse "",
        } },

        .resource_overview => .{
            .resource_overview = .{
                .group = (try optionalString(aa, params, "group")) orelse "",
                // **A pid that does not fit is refused, not cast.** `@intCast`
                // here was a panic -- Debug and ReleaseSafe both -- on a
                // `{"pid": 4294967296}` from any terminal, and this tool is
                // callable by every plugin as well. A request that cannot be
                // answered as asked is an error, not a crash.
                .pid = std.math.cast(u32, try optionalU64(params, "pid", 0)) orelse return error.BadParams,
            },
        },

        // The screenshot tools carry each parameter as the JSON it arrived
        // as; `screenshot.zig` decides what a value may be. The names were
        // checked above, against the same structs.
        .screenshot_windows => .screenshot_windows,
        .screenshot_interactive => .screenshot_interactive,
        inline .screenshot_capture,
        .screenshot_annotate,
        .screenshot_long,
        .screenshot_info,
        .screenshot_list,
        => |m| @unionInit(
            rpc.Request,
            @tagName(m),
            try rawParams(@FieldType(rpc.Request, @tagName(m)), aa, params),
        ),

        .terminal_open => .{
            .terminal_open = .{
                .cwd = (try optionalString(aa, params, "cwd")) orelse "",
                .watch = optionalBool(params, "watch", false),
                .place = try placeParam(aa, params),
                .worktree = (try optionalString(aa, params, "worktree")) orelse "",
                .limits = limitsParam(params),
            },
        },

        .role_list => .role_list,
        .role_put => .{
            .role_put = .{
                // **An object, written back out as text.** The host parses it
                // with the same function that reads `personas.json`; handing it
                // a string the caller typed would have been a second format
                // (JSON inside a JSON string) that nobody writes correctly by
                // hand.
                .role = blk: {
                    const given = params orelse return error.BadParams;
                    const v = given.get("role") orelse return error.BadParams;
                    if (v != .object) return error.BadParams;
                    break :blk try std.json.Stringify.valueAlloc(aa, v, .{});
                },
            },
        },
        .role_delete => .{ .role_delete = .{
            .key = try requireString(aa, params, "key"),
        } },
        .launcher_list => .launcher_list,
        // An object written back out as text, as `role_put` carries a role:
        // the host reads it with the function that reads launchers.json.
        .launcher_put => .{ .launcher_put = .{
            .launcher = blk: {
                const given = params orelse return error.BadParams;
                const v = given.get("launcher") orelse return error.BadParams;
                if (v != .object) return error.BadParams;
                break :blk try std.json.Stringify.valueAlloc(aa, v, .{});
            },
        } },
        .launcher_delete => .{ .launcher_delete = .{
            .key = try requireString(aa, params, "key"),
        } },
        .squad_list => .squad_list,
        // An object written back out as text, as `role_put` carries a role.
        .squad_put => .{ .squad_put = .{
            .squad = blk: {
                const given = params orelse return error.BadParams;
                const v = given.get("squad") orelse return error.BadParams;
                if (v != .object) return error.BadParams;
                break :blk try std.json.Stringify.valueAlloc(aa, v, .{});
            },
        } },
        .squad_delete => .{ .squad_delete = .{
            .key = try requireString(aa, params, "key"),
        } },
        .role_launcher_set => .{ .role_launcher_set = .{
            .role = try requireString(aa, params, "role"),
            .launcher = try requireString(aa, params, "launcher"),
            .on = try requireBool(params, "on"),
        } },
        .role_clis => .{ .role_clis = .{
            .refresh = optionalBool(params, "refresh", false),
        } },
        .role_launch => .{
            .role_launch = .{
                // Left out only with `task` and `member`: the seat names the role.
                .key = (try optionalString(aa, params, "key")) orelse "",
                .task = try optionalU64(params, "task", 0),
                .member = (try optionalString(aa, params, "member")) orelse "",
                .cli = (try optionalString(aa, params, "cli")) orelse "",
                .cwd = (try optionalString(aa, params, "cwd")) orelse "",
                // The same reading as `terminal_open`'s, from the same function.
                .place = try placeParam(aa, params),
                // A terminal that is already open, by its id; left out, one
                // is opened where `place` says.
                .in = try optionalIdParam(params, "in"),
                // A terminal whose tab the new one is opened in (task 1571).
                .beside = try optionalIdParam(params, "beside"),
                .worktree = (try optionalString(aa, params, "worktree")) orelse "",
                // The group the worker goes in (task 1971); left out, the
                // caller's own.
                .group = (try optionalString(aa, params, "group")) orelse "",
                .limits = limitsParam(params),
            },
        },
        .worktree_status => .{ .worktree_status = .{
            .name = (try optionalString(aa, params, "name")) orelse "",
            .repo = (try optionalString(aa, params, "repo")) orelse "",
            .task = try optionalU64(params, "task", 0),
        } },
        .worktree_remove => .{ .worktree_remove = .{
            .name = (try optionalString(aa, params, "name")) orelse "",
            .repo = (try optionalString(aa, params, "repo")) orelse "",
            .task = try optionalU64(params, "task", 0),
        } },

        .terminal_action => .{ .terminal_action = .{
            .id = try requireId(params),
            .action = try requireString(aa, params, "action"),
        } },

        .terminal_key => .{ .terminal_key = .{
            .id = try requireId(params),
            .key = try requireString(aa, params, "key"),
        } },

        // **The one nested parameter on this surface**, and it is handed on
        // as text rather than modelled here: the tree belongs to the apprt,
        // and a structure re-declared at this layer would be a second model
        // of something this side does not own.
        .terminal_layout => .{
            .terminal_layout = .{
                // Optional only when `into` says where the shape goes; see
                // `layoutInto`.
                .id = (try optionalIdParam(params, "id")) orelse 0,
                .into = try layoutInto(params),
                .layout = blk: {
                    const o = params orelse return error.BadParams;
                    const v = o.get("layout") orelse return error.BadParams;
                    var buf: std.Io.Writer.Allocating = .init(aa);
                    std.json.Stringify.value(v, .{}, &buf.writer) catch return error.BadParams;
                    break :blk buf.written();
                },
            },
        },

        .terminal_tab_move => .{ .terminal_tab_move = .{
            .id = try requireId(params),
            .index = std.math.cast(u32, try requireU64(params, "index")) orelse return error.BadParams,
            .window = (try optionalIdParam(params, "window")) orelse 0,
        } },

        .terminal_stack => .{ .terminal_stack = .{
            .id = try requireId(params),
            .onto = (try optionalIdParam(params, "onto")) orelse return error.BadParams,
        } },

        .terminal_answer_prompt => .{
            .terminal_answer_prompt = .{
                .id = try requireId(params),
                // Defaults to the highlighted option, which is the one a box
                // takes on a bare return -- so a caller that omits it gets the
                // same thing a person pressing return would.
                .choice = @intCast(@min(try optionalU64(params, "choice", 1), 255)),
                // Both or neither. One on its own is a caller that meant to
                // be checked and would not be.
                .state_at_ms = try momentWith(params, "state_at_ms", "event_at_ms"),
                .event_at_ms = try momentWith(params, "event_at_ms", "state_at_ms"),
            },
        },

        .group_history => .{ .group_history = .{
            .group = try requireString(aa, params, "group"),
            .before_seq = try optionalU64(params, "before_seq", 0),
            .limit = try optionalU64(params, "limit", 0),
            .since_ms = try optionalI64(params, "since_ms", 0),
            .until_ms = try optionalI64(params, "until_ms", 0),
            .match = (try optionalString(aa, params, "match")) orelse "",
        } },

        .record_list => .{ .record_list = .{
            .group = (try optionalString(aa, params, "group")) orelse "",
            .project = (try optionalString(aa, params, "project")) orelse "",
            .task = try optionalU64(params, "task", 0),
            .terminal = try optionalIdParam(params, "terminal"),
            .session_id = (try optionalString(aa, params, "session_id")) orelse "",
            .since_ms = try optionalI64(params, "since_ms", 0),
            .until_ms = try optionalI64(params, "until_ms", 0),
            .cursor = try optionalU64(params, "cursor", 0),
            .limit = try optionalU64(params, "limit", 0),
        } },

        .record_search => .{ .record_search = .{
            .query = try requireString(aa, params, "query"),
            .group = (try optionalString(aa, params, "group")) orelse "",
            .project = (try optionalString(aa, params, "project")) orelse "",
            .task = try optionalU64(params, "task", 0),
            .terminal = try optionalIdParam(params, "terminal"),
            .session_id = (try optionalString(aa, params, "session_id")) orelse "",
            .since_ms = try optionalI64(params, "since_ms", 0),
            .until_ms = try optionalI64(params, "until_ms", 0),
            .after_file = try optionalU64(params, "after_file", 0),
            .after_line = try optionalU64(params, "after_line", 0),
        } },

        .record_read => .{ .record_read = .{
            .terminal = try requireIdNamed(params, "terminal"),
            .day = try requireString(aa, params, "day"),
            .part = try optionalU64(params, "part", 1),
            .from_line = try optionalU64(params, "from_line", 0),
            .limit = try optionalU64(params, "limit", 0),
        } },

        .log_list => .log_list,

        .log_read => .{ .log_read = .{
            .name = try requireString(aa, params, "name"),
            .from_line = try optionalMaybeU64(params, "from_line"),
            .limit = try optionalU64(params, "limit", 0),
        } },

        .task_history => .{ .task_history = .{
            .group = try requireString(aa, params, "group"),
            .before_seq = try optionalU64(params, "before_seq", 0),
            .limit = try optionalU64(params, "limit", 0),
        } },

        .plugin_list => .{ .plugin_list = .{
            .key = (try optionalString(aa, params, "key")) orelse "",
        } },

        .plugin_configure => .{ .plugin_configure = .{
            .key = try requireString(aa, params, "key"),
            .enabled = optionalBoolOrNull(params, "enabled"),
            .params = try optionalParams(aa, params, "params"),
        } },

        .plugin_test => .{ .plugin_test = .{
            .key = try requireString(aa, params, "key"),
        } },

        .task_create => .{
            .task_create = .{
                .group = try requireString(aa, params, "group"),
                .title = try requireString(aa, params, "title"),
                // Carried as given; the rpc layer refuses an empty body
                // with the sentence that says why (task 3499). `""` here is
                // "not given", and a task from before the field is the only
                // thing allowed to read as that.
                .body = (try optionalString(aa, params, "body")) orelse "",
                .acceptance = (try optionalString(aa, params, "acceptance")) orelse "",
                .related = try optionalU64s(aa, params, "related"),
                // **Optional here and required one level up**, deliberately: a
                // missing kind and a misspelt one are the same mistake to the
                // caller, and answering both with the one sentence that lists
                // the four names is worth more than telling it which of the two
                // ways it got it wrong.
                .kind = (try optionalString(aa, params, "kind")) orelse "",
                .squad = (try optionalString(aa, params, "squad")) orelse "",
                .members = try optionalStrings(aa, params, "members"),
                .worktree = (try optionalString(aa, params, "worktree")) orelse "",
            },
        },

        .task_edit => .{
            .task_edit = .{
                .task = try requireU64(params, "task"),
                // Empty means "leave this one alone". Both empty is refused
                // above rather than treated as a successful no-op: a call that
                // changes nothing and answers `ok` reads as a change that
                // happened.
                .title = (try optionalString(aa, params, "title")) orelse "",
                .kind = (try optionalString(aa, params, "kind")) orelse "",
                // A body may be cleared by an edit (a task that turned out
                // to be a duplicate), so "not given" and "" are told apart
                // by whether the key is there.
                .body = (try optionalString(aa, params, "body")) orelse "",
                .body_given = params != null and params.?.get("body") != null,
                .acceptance = (try optionalString(aa, params, "acceptance")) orelse "",
                .acceptance_given = params != null and params.?.get("acceptance") != null,
                .related = try optionalU64s(aa, params, "related"),
                .related_given = params != null and params.?.get("related") != null,
            },
        },

        .task_assign => .{
            .task_assign = .{
                .task = try requireU64(params, "task"),

                // No default, for `set_watch`'s reason: a call that failed to
                // say which terminal it meant would take the task off whoever
                // had it, and quietly.
                .id = try requireId(params),

                // Off unless asked: see `rpc.Request.task_assign`.
                .fresh = optionalBool(params, "fresh", false),
                .alias = (try optionalString(aa, params, "alias")) orelse "",
            },
        },

        .task_dispatch => .{ .task_dispatch = .{
            .task = try requireU64(params, "task"),
            .text = try requireString(aa, params, "text"),
            .seat = (try optionalString(aa, params, "seat")) orelse "",
        } },

        .task_close => .{ .task_close = .{
            .task = try requireU64(params, "task"),
            .conclusion = (try optionalString(aa, params, "conclusion")) orelse "",
            .release = (try optionalString(aa, params, "release")) orelse "",
        } },

        .task_cancel => .{ .task_cancel = .{
            .task = try requireU64(params, "task"),
            .reason = (try optionalString(aa, params, "reason")) orelse "",
        } },

        .task_progress => .{ .task_progress = .{
            .task = try requireU64(params, "task"),
            .progress = try requireString(aa, params, "progress"),
            .reason = (try optionalString(aa, params, "reason")) orelse "",
        } },

        .task_detail => .{ .task_detail = .{
            .task = try requireU64(params, "task"),
            .channel_before = try optionalU64(params, "channel_before", 0),
            .channel_limit = try optionalU64(params, "channel_limit", 0),
            .history_before_seq = try optionalU64(params, "history_before_seq", 0),
            .history_limit = try optionalU64(params, "history_limit", 0),
        } },

        // **Every filter is carried, and dropping one here is not a
        // narrower answer -- it is the whole panel.** Until 2026-11-12
        // this arm read `group` and nothing else, so `limit`, `before`,
        // `state`, `owner` and `match` were accepted by
        // `rejectUnknownParams` (they are fields of the payload) and then
        // thrown away one line later. `task_list` answered every question
        // with everything it had, and nothing anywhere said so: the caller
        // asked for five rows of open work and got the panel.
        .task_list => .{
            .task_list = .{
                .group = try requireString(aa, params, "group"),
                .limit = try optionalU64(params, "limit", 0),
                .before = try optionalU64(params, "before", 0),
                // The word is the host's to judge: `state` names the panel's
                // enum, and only the host knows those names. Carried as written
                // so a misspelling is a refusal (`BadState`) rather than a
                // silent "no filter at all".
                .state = (try optionalString(aa, params, "state")) orelse "",
                // Same id forms every other terminal id takes -- a number or
                // the `0x…` string -- and absent or null is nobody (`0`), which
                // is what "every owner" means to the panel.
                .owner = (try optionalIdParam(params, "owner")) orelse 0,
                .match = (try optionalString(aa, params, "match")) orelse "",
            },
        },

        // A number past `u32` is still a number of minutes, and too many:
        // it is held at one past the limit so that the answer says so.
        .alarm_set => .{ .alarm_set = .{
            .group = try requireString(aa, params, "group"),
            .minutes = @intCast(@min(try requireU64(params, "minutes"), std.math.maxInt(u32))),
            .note = (try optionalString(aa, params, "note")) orelse "",
        } },
        .alarm_list => .{ .alarm_list = .{
            .group = try requireString(aa, params, "group"),
        } },
        .alarm_cancel => .{ .alarm_cancel = .{
            .group = try requireString(aa, params, "group"),
            .id = try requireU64(params, "id"),
        } },
    };

    return value;
}

/// A payload whose every field is the raw JSON text of the parameter with
/// that name, and empty when the parameter was not given.
fn rawParams(comptime T: type, aa: Allocator, params: ?std.json.ObjectMap) ParseError!T {
    var out: T = .{};
    const obj = params orelse return out;
    inline for (@typeInfo(T).@"struct".fields) |f| {
        if (obj.get(f.name)) |v| {
            var buf: std.Io.Writer.Allocating = .init(aa);
            std.json.Stringify.value(v, .{}, &buf.writer) catch return error.BadParams;
            @field(out, f.name) = buf.written();
        }
    }
    return out;
}

fn requireId(params: ?std.json.ObjectMap) ParseError!Bus.Id {
    return requireIdNamed(params, "id");
}

fn requireIdNamed(params: ?std.json.ObjectMap, key: []const u8) ParseError!Bus.Id {
    const p = params orelse return error.BadParams;
    const v = p.get(key) orelse return error.BadParams;
    return switch (v) {
        .integer => |i| if (i < 0) error.BadParams else @intCast(i),

        // `0` as the base lets Zig read the `0x` prefix the host writes.
        .string => |s| std.fmt.parseUnsigned(Bus.Id, s, 0) catch error.BadParams,

        else => error.BadParams,
    };
}

/// `into`, for `terminal_layout` (task 1571): `{"new_tab_beside":"0x…"}` or
/// `{"new_window":true}`, exactly one of them. Anything else is refused --
/// a key spelled wrong read as "no into" would lay the shape out over the
/// tab `id` names, which is the one thing the caller was trying not to do.
///
/// **And `id` is required without it**: with neither there is no tab to lay
/// out and nowhere new to put one.
fn layoutInto(params: ?std.json.ObjectMap) ParseError!rpc.LayoutInto {
    const p = params orelse return error.BadParams;
    const v = p.get("into") orelse {
        if (p.get("id") == null) return error.BadParams;
        return .none;
    };
    if (v == .null) {
        if (p.get("id") == null) return error.BadParams;
        return .none;
    }
    // Both is refused rather than one of them winning: a caller who named a
    // tab and a new place for the shape meant one of them, and which one is
    // a guess.
    if (p.get("id") != null) return error.BadParams;
    const o = switch (v) {
        .object => |o| o,
        else => return error.BadParams,
    };
    if (o.count() != 1) return error.BadParams;
    if (o.get("new_window")) |w| {
        if (w != .bool or !w.bool) return error.BadParams;
        return .new_window;
    }
    if (o.get("new_tab_beside") != null) {
        const id = try requireIdNamed(o, "new_tab_beside");
        if (id == 0) return error.BadParams;
        return .{ .new_tab_beside = id };
    }
    return error.BadParams;
}

/// A terminal id that may be left out: absent or `null` is none, and one
/// that is there is read as `requireIdNamed` reads it -- a malformed id is
/// refused, not taken for "none", which would open a terminal the caller
/// did not ask for.
fn optionalIdParam(params: ?std.json.ObjectMap, key: []const u8) ParseError!?Bus.Id {
    const p = params orelse return null;
    const v = p.get(key) orelse return null;
    if (v == .null) return null;
    return try requireIdNamed(params, key);
}

/// An array of terminal ids, each in either form `requireIdNamed` takes.
/// Absent or `null` is the empty list; anything else malformed is refused
/// whole rather than read as far as it goes -- a list of names half-read is
/// a post that reaches some of the people it was for.
fn optionalIds(
    aa: Allocator,
    params: ?std.json.ObjectMap,
    key: []const u8,
) ParseError![]const Bus.Id {
    const p = params orelse return &.{};
    const v = p.get(key) orelse return &.{};
    const items = switch (v) {
        .null => return &.{},
        .array => |arr| arr.items,
        else => return error.BadParams,
    };
    const out = try aa.alloc(Bus.Id, items.len);
    for (items, out) |item, *id| id.* = switch (item) {
        .integer => |i| if (i < 0) return error.BadParams else @intCast(i),
        .string => |str| std.fmt.parseUnsigned(Bus.Id, str, 0) catch return error.BadParams,
        else => return error.BadParams,
    };
    return out;
}

/// An array of strings. Absent or `null` is the empty list; anything else
/// malformed is refused whole, as `optionalIds` does.
fn optionalStrings(
    aa: Allocator,
    params: ?std.json.ObjectMap,
    key: []const u8,
) ParseError![]const []const u8 {
    const p = params orelse return &.{};
    const v = p.get(key) orelse return &.{};
    const items = switch (v) {
        .null => return &.{},
        .array => |arr| arr.items,
        else => return error.BadParams,
    };
    const out = try aa.alloc([]const u8, items.len);
    for (items, out) |item, *str| str.* = switch (item) {
        .string => |t| try aa.dupe(u8, t),
        else => return error.BadParams,
    };
    return out;
}

fn requireString(
    aa: Allocator,
    params: ?std.json.ObjectMap,
    key: []const u8,
) ParseError![]const u8 {
    return (try optionalString(aa, params, key)) orelse error.BadParams;
}

/// A list of numbers, absent or null as none (task 3499).
fn optionalU64s(
    aa: Allocator,
    params: ?std.json.ObjectMap,
    key: []const u8,
) ParseError![]const u64 {
    const p = params orelse return &.{};
    const v = p.get(key) orelse return &.{};
    const items = switch (v) {
        .null => return &.{},
        .array => |arr| arr.items,
        else => return error.BadParams,
    };
    const out = try aa.alloc(u64, items.len);
    for (items, out) |item, *n| n.* = switch (item) {
        .integer => |i| if (i < 0) return error.BadParams else @intCast(i),
        else => return error.BadParams,
    };
    return out;
}

/// Whether every key in `params` is a field of this method's payload.
///
/// Void payloads take no parameters at all; a caller sending some has
/// misunderstood the method, and saying so is cheaper than ignoring them.
fn rejectUnknownParams(method: rpc.Method, params: std.json.Value) ParseError!void {
    const obj = switch (params) {
        .object => |o| o,
        .null => return,
        else => return error.BadParams,
    };

    switch (method) {
        inline else => |m| {
            const Payload = @FieldType(rpc.Request, @tagName(m));
            if (Payload == void) {
                if (obj.count() > 0) return error.BadParams;
                return;
            }

            const fields = @typeInfo(Payload).@"struct".fields;
            var it = obj.iterator();
            key: while (it.next()) |entry| {
                inline for (fields) |f| {
                    if (std.mem.eql(u8, f.name, entry.key_ptr.*)) continue :key;
                }
                return error.BadParams;
            }
        },
    }
}

/// A boolean that has to be there.
///
/// Separate from `optionalBool` on purpose: a default is a decision about
/// what silence means, and for some fields silence has no honest reading.
/// What `polter +hook` sends. `event` and `cli` are required; the rest is
/// whatever that event carries. The text is cut to `max_text_bytes` here
/// as well as in `+hook`: this end cannot assume the other one did.
fn parseAgentEvent(aa: Allocator, params: ?std.json.ObjectMap) ParseError!AgentEvent.Event {
    const name = try requireString(aa, params, "event");
    const kind = std.meta.stringToEnum(AgentEvent.Kind, name) orelse return error.BadParams;
    const text = try optionalString(aa, params, "text");
    const input = try optionalString(aa, params, "input");
    return .{
        .event = kind,
        .cli = try requireString(aa, params, "cli"),
        .session_id = try optionalString(aa, params, "session_id"),
        .agent_id = try optionalString(aa, params, "agent_id"),
        .transcript_path = try optionalString(aa, params, "transcript_path"),
        .detail = try optionalString(aa, params, "detail"),
        .note = try optionalString(aa, params, "note"),
        .text = if (text) |t| AgentEvent.cutBytes(t, AgentEvent.max_text_bytes) else null,
        .text_bytes = try optionalU64(params, "text_bytes", if (text) |t| t.len else 0),
        .input = if (input) |t| AgentEvent.cutBytes(t, AgentEvent.max_input_bytes) else null,
        .input_bytes = try optionalU64(params, "input_bytes", if (input) |t| t.len else 0),
        .waiting_on_background = optionalBool(params, "waiting_on_background", false),
        .context_used = try contextUsed(params),
    };
}

/// `context_used` of an `agent_event`: whole percent, 0-100, or absent --
/// which for `context_reported` is the CLI having no number yet, and is
/// never read as 0. Anything else is a mistake, refused rather than kept
/// as a number nobody said.
fn contextUsed(params: ?std.json.ObjectMap) ParseError!?u8 {
    const p = params orelse return null;
    const v = p.get("context_used") orelse return null;
    return switch (v) {
        .null => null,
        .integer => |i| if (i < 0 or i > 100) error.BadParams else @intCast(i),
        else => error.BadParams,
    };
}

/// `choices` for `files_commit`: an array, each one `"use_mine"`,
/// `"use_theirs"`, `"both"` or `{"edit": "<text>"}`. Absent is none. **One
/// that is none of those refuses the whole call**: a choice that was guessed
/// at is a conflict resolved in a way nobody picked.
pub fn parseChoices(aa: Allocator, params: ?std.json.ObjectMap) ParseError![]const rpc.files.Merge.Choice {
    const p = params orelse return &.{};
    const v = p.get("choices") orelse return &.{};
    const items = switch (v) {
        .null => return &.{},
        .array => |arr| arr.items,
        else => return error.BadParams,
    };
    const out = try aa.alloc(rpc.files.Merge.Choice, items.len);
    for (items, out) |item, *c| c.* = switch (item) {
        .string => |w| if (std.mem.eql(u8, w, "use_mine"))
            .use_mine
        else if (std.mem.eql(u8, w, "use_theirs"))
            .use_theirs
        else if (std.mem.eql(u8, w, "both"))
            .both
        else
            return error.BadParams,
        .object => |o| switch (o.get("edit") orelse return error.BadParams) {
            .string => |t| .{ .edit = t },
            else => return error.BadParams,
        },
        else => return error.BadParams,
    };
    return out;
}

/// `place`, for `terminal_open` and `role_launch` alike.
///
/// **An unknown word is `auto`, not an error.** The three names are a hint
/// about intent, and a caller that guessed one gets the sensible placement
/// rather than a failed open -- but a caller that meant `tab` and typed it
/// correctly gets the guarantee.
fn placeParam(aa: Allocator, params: ?std.json.ObjectMap) ParseError!rpc.Placement {
    const w = (try optionalString(aa, params, "place")) orelse return .auto;
    if (std.mem.eql(u8, w, "tab")) return .tab;
    if (std.mem.eql(u8, w, "here")) return .here;
    // Read, so that it can be refused by name rather than become `auto`.
    if (std.mem.eql(u8, w, "stack")) return .stack;
    return .auto;
}

fn requireBool(params: ?std.json.ObjectMap, key: []const u8) ParseError!bool {
    const p = params orelse return error.BadParams;
    return switch (p.get(key) orelse return error.BadParams) {
        .bool => |b| b,
        else => error.BadParams,
    };
}

fn optionalString(
    aa: Allocator,
    params: ?std.json.ObjectMap,
    key: []const u8,
) ParseError!?[]const u8 {
    const p = params orelse return null;
    const v = p.get(key) orelse return null;
    return switch (v) {
        .string => |s| try aa.dupe(u8, s),
        else => error.BadParams,
    };
}

fn requireU64(params: ?std.json.ObjectMap, key: []const u8) ParseError!u64 {
    const p = params orelse return error.BadParams;
    const v = p.get(key) orelse return error.BadParams;
    return switch (v) {
        .integer => |i| if (i < 0) error.BadParams else @intCast(i),
        else => error.BadParams,
    };
}

/// Defaults to showing nothing of what came before. Adding somebody to a
/// group should not hand them the backlog unless that was asked for.
fn optionalHistory(params: ?std.json.ObjectMap) ParseError!rpc.History {
    const p = params orelse return .none;
    const v = p.get("history") orelse return .none;
    return switch (v) {
        .string => |str| std.meta.stringToEnum(rpc.History, str) orelse
            error.BadParams,
        else => error.BadParams,
    };
}

/// The same, for a value that may be negative.
///
/// Wall-clock milliseconds are what needs this: they are `i64` everywhere in
/// this program because an instant before 1970 is a real instant, and a
/// parser that refused one would refuse a clock that is merely set wrong.
fn optionalI64(
    params: ?std.json.ObjectMap,
    key: []const u8,
    default: i64,
) ParseError!i64 {
    const p = params orelse return default;
    const v = p.get(key) orelse return default;
    return switch (v) {
        .integer => |i| i,
        else => error.BadParams,
    };
}

/// The same, but able to say "the caller did not mention it".
///
/// ⚠️ **Absent and zero are two different instructions for `group_read`**,
/// and folding them into one value is what made a polling caller read the
/// same oldest batch forever: not saying `since` means "carry on from where
/// I am", and saying `since: 0` means "from the beginning of what I may
/// see". A `u64` with a default cannot hold both.
/// `no_tool_call_ms`: absent leaves it, `null` gives it back to the
/// configuration, a whole number sets it (#62).
fn callsThreshold(params: ?std.json.ObjectMap) ParseError!rpc.CallsThreshold {
    const p = params orelse return .keep;
    const v = p.get("no_tool_call_ms") orelse return .keep;
    return switch (v) {
        .null => .configured,
        .integer => |i| if (i < 0) error.BadParams else .{ .ms = @intCast(i) },
        else => error.BadParams,
    };
}

fn optionalMaybeU64(
    params: ?std.json.ObjectMap,
    key: []const u8,
) ParseError!?u64 {
    const p = params orelse return null;
    const v = p.get(key) orelse return null;
    return switch (v) {
        .integer => |i| if (i < 0) error.BadParams else @as(u64, @intCast(i)),
        else => error.BadParams,
    };
}

/// One of a pair of moments that mean something only together: absent when
/// both are, refused when only this one or only the other is there.
fn momentWith(
    params: ?std.json.ObjectMap,
    key: []const u8,
    other: []const u8,
) ParseError!?u64 {
    const mine = try optionalMaybeU64(params, key);
    const theirs = try optionalMaybeU64(params, other);
    if ((mine == null) != (theirs == null)) return error.BadParams;
    return mine;
}

fn optionalU64(
    params: ?std.json.ObjectMap,
    key: []const u8,
    default: u64,
) ParseError!u64 {
    const p = params orelse return default;
    const v = p.get(key) orelse return default;
    return switch (v) {
        .integer => |i| if (i < 0) error.BadParams else @intCast(i),
        else => error.BadParams,
    };
}

fn optionalU16(
    params: ?std.json.ObjectMap,
    key: []const u8,
    default: u16,
) ParseError!u16 {
    const p = params orelse return default;
    const v = p.get(key) orelse return default;
    return switch (v) {
        .integer => |i| if (i < 0 or i > std.math.maxInt(u16))
            error.BadParams
        else
            @intCast(i),
        else => error.BadParams,
    };
}

/// `limits` (task 1993). What is wrong with it is the reply, naming the key
/// (`rpc.LimitsParam`); its strings are static, so nothing is allocated.
fn limitsParam(params: ?std.json.ObjectMap) rpc.LimitsParam {
    const given = params orelse return .absent;
    const v = given.get("limits") orelse return .absent;
    if (v == .null) return .absent;
    var why: []const u8 = "";
    const l = rpc.limits.parse(v, &why) catch return .{ .bad = why };
    return .{ .given = l };
}

fn optionalBool(params: ?std.json.ObjectMap, key: []const u8, default: bool) bool {
    const p = params orelse return default;
    const v = p.get(key) orelse return default;
    return switch (v) {
        .bool => |b| b,
        else => default,
    };
}

/// `null` when the field is absent, so "not mentioned" and "set to false"
/// stay different things -- a configure that only changes a parameter
/// must not read as a request to switch the plugin off.
fn optionalBoolOrNull(params: ?std.json.ObjectMap, key: []const u8) ?bool {
    const p = params orelse return null;
    const v = p.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,

        // Not a bool is not a request either. Reading `"true"` as true
        // would have a typo switch something on.
        else => null,
    };
}

/// The `params` object as name/value pairs.
///
/// Strings only, and a non-string is `BadParams` rather than skipped: a
/// caller that wrote a number meant something by it, and dropping the
/// field silently would have it believe a value was set.
fn optionalParams(
    aa: Allocator,
    params: ?std.json.ObjectMap,
    key: []const u8,
) ParseError![]const Plugin.Param {
    const p = params orelse return &.{};
    const v = p.get(key) orelse return &.{};
    const obj = switch (v) {
        .object => |o| o,
        else => return error.BadParams,
    };

    var out: std.ArrayListUnmanaged(Plugin.Param) = .empty;
    var it = obj.iterator();
    while (it.next()) |kv| {
        const value = switch (kv.value_ptr.*) {
            .string => |str| str,
            else => return error.BadParams,
        };
        try out.append(aa, .{
            .name = try aa.dupe(u8, kv.key_ptr.*),
            .value = try aa.dupe(u8, value),
        });
    }
    return out.items;
}

/// What a terminal looks like in `terminal_list`.
///
/// Durations and bookkeeping, never screen contents. The supervisor calls
/// `terminal_read` if it wants to know what is actually on a screen, which
/// keeps both the reading and the judgement on its side.
/// Where a terminal stands with the groups: what `me` adds to what it
/// says of the terminal itself.
///
/// **Each of the three is always said.** A terminal in no group is told
/// an empty list, and one nobody started for a group is told `null`: an
/// agent asking "which group am I for" is answered either way, and never
/// left to read a missing key as "ask again later".
pub const Membership = struct {
    /// The groups this terminal is in, in the order `group_list` gives.
    groups: []const []const u8,
    /// The ones among them it is the supervisor of -- by the control
    /// room's rule (`ControlRoom.stewardOfGroup`), which is one supervisor
    /// to a group.
    supervisor_of: []const []const u8,
    /// The group the person started this terminal for from the control
    /// room, in this run. Null when it was not started that way.
    started_for: ?[]const u8,
    /// For each group in `supervisor_of`: the project it is tied to, and
    /// when it is tied to none, why (`Projects.Why`).
    projects: []const GroupProject,

    pub const GroupProject = struct {
        group: []const u8,
        /// Only which of the three it is; the name is `project`.
        tie: Chat.ProjectTie,
        project: ?[]const u8,
        why: Projects.Why,
    };
};

pub const TerminalInfo = struct {
    id: Bus.Id,
    role: Bus.Role = .none,
    duty: Bus.Duty = .off,

    /// Whether the user is holding this terminal to its work, so it may
    /// not be clocked off.
    held: bool = false,

    /// Whether the user has put this terminal out of reach.
    ///
    /// Reported so it is known before it is hit. Every other reason a call
    /// is refused can be worked out from this listing -- roles and watches
    /// are all here -- so a shield that only showed up as a rejection
    /// would be the one refusal an agent could not account for, and it
    /// would go looking for a bug instead of reading a decision.
    shielded: bool = false,

    /// The colour the pane is shown in (task 1699): what the user gave it,
    /// and `purple` for a supervisor given none -- the colour a person
    /// sees, so "the orange one" in their words finds the terminal here.
    color: Bus.PaneColor = .none,

    /// Whether the user keeps workers out of this terminal (task 1699).
    /// It takes nothing out of reach; `role_launch` will not start an
    /// agent in it or beside it.
    workers: Bus.Workers = .allowed,

    watching: bool = false,

    /// Where it is working, and what its tab says.
    ///
    /// These two are here because they are the only things that can be put
    /// back for *any* terminal. What runs inside one may be an agent, or it
    /// may be somebody's shell with a build half finished in it -- so
    /// "resume the session" does not generalise, and "same directory, same
    /// tab name" does. They are also the only handle the supervisor has for
    /// telling last night's notes apart from what is on screen now.
    cwd: []const u8 = "",
    title: []const u8 = "",

    /// How long the screen has been unchanged, when anybody is measuring.
    ///
    /// Null for a terminal nobody is minding: it is not sampled at all, and
    /// reporting `0` would read as "busy this instant", which is the
    /// opposite of not knowing.
    quiet_ms: ?u64 = null,

    /// How many times the supervisor has been told this terminal is quiet
    /// since it last resumed. The clock-out skill counts against this.
    /// Null on the same terms as `quiet_ms`.
    rounds: ?u16 = null,

    /// Whether the sampling behind a watch is known to be running: see
    /// `Bus.Sampling`. Null, and left out, for a terminal nobody watches.
    /// ⚠️ `watching` is the mark; this is whether anything is measuring
    /// under it -- the two were one field, and a mark with nothing under
    /// it read as a watch (task 731).
    sampling: ?Bus.Sampling = null,

    /// Which groups it is in, is the supervisor of, and was started for.
    /// Filled for `me` only: null everywhere else, and left out of the
    /// JSON then. Null from `me` means the host could not say.
    membership: ?Membership = null,

    /// How long since this terminal's agent last called a Polter tool.
    /// Null, and left out, for one that never has -- a plain shell, or an
    /// agent that has not started -- which is not the same answer as "a
    /// long time". A second clock beside `quiet_ms`, not a refinement of
    /// it: a screen stuck on a retry loop keeps changing and calls nothing.
    /// See `Bus.Entry.last_call_ms`.
    call_silent_ms: ?u64 = null,

    /// Which window and which tab this terminal is in, as two opaque keys.
    ///
    /// **Only equality means anything.** They are not handles, nothing may
    /// be looked up by them, and they do not survive a restart. Two
    /// terminals are in the same window when their `window` values are
    /// equal, and in the same tab when their `tab` values are.
    ///
    /// The pair is what the supervisor needs to tell "the user split one tab
    /// into four" from "four unrelated terminals", which before this could
    /// only be guessed at from `cwd` and `title` -- and a guess that is
    /// wrong reads exactly like one that is right.
    ///
    /// ⚠️ **Null is "nobody said", never "they are not together."** The core
    /// does not know this; it has to ask the apprt, and an apprt that does
    /// not implement the question leaves both null. GTK is exactly that, so
    /// on Linux every terminal reports null and a caller that reads null as
    /// "separate windows" would be inventing an arrangement.
    window: ?u64 = null,

    /// Whether the terminal is in a window or tab that can show it
    /// (task 3137), said by the host through
    /// `ghostty_surface_poltergeist_housed` and kept as `Bus.Entry.unhoused`.
    ///
    /// **This is the field `window`/`tab` cannot be.** Those are null twice
    /// over -- because a terminal is in no tab, and because the apprt does
    /// not answer that question at all (GTK) -- so a reader who takes null
    /// for "closed" invents an arrangement, and one who takes it for "not
    /// known" cannot see a closed terminal. `shown` answers the first
    /// question on its own: `false` is the host saying it took this
    /// terminal's view out of every window and tab.
    ///
    /// **What `false` does not mean.** Not "gone": on macOS a closed pane's
    /// terminal is kept (for the undo, and for longer -- see issue #25), so
    /// `terminal_read` still reads it, `terminal_send` still reaches its
    /// shell, and its processes are still counted. It is a seat nobody can
    /// see, which is exactly what a closing worker's pane leaves behind.
    ///
    /// **No default**, on `agent_present`'s terms: a site that forgot it
    /// would report every terminal as on screen, and the empty seat this
    /// field exists to make visible would be invisible again.
    shown: bool,
    tab: ?u64 = null,

    /// Where that tab stands in its window's strip, from 0, and what the
    /// strip calls it (task 1571) -- what `terminal_tab_move` takes and what
    /// the person sees. Null, and left out, when the apprt did not say.
    tab_index: ?u32 = null,
    tab_title: ?[]const u8 = null,

    /// The Polter-made worktree it stands in (task 1702); absent when none.
    worktree: ?rpc.worktree.Tag = null,

    /// What the agent CLI in it has said through its hooks. See `Bus.Agent`.
    ///
    /// ⚠️ **Always there, and no default** (task 880). It used to be left out
    /// for a terminal whose hooks are `none`, while `terminal_turn` said
    /// `hooks: "none"` about the same terminal -- two answers to one
    /// question, and an absent key is also what an older host or a dropped
    /// field looks like. `hooks: "none"` is the answer "known, and there are
    /// none"; a construction site that forgets this field does not compile.
    agent: AgentView,

    /// Whether an agent is connected from this terminal right now
    /// (`Server.agentPresent`: a live sidecar connection, which a bare shell
    /// cannot fake). #63: an agent that exits leaves `agent` -- its hooks'
    /// last state -- and every other field here as they were, so a worker
    /// that had gone read exactly like one standing by. **No default**, on
    /// `agent`'s terms: a row that forgot it would say "no agent" about
    /// every terminal.
    ///
    /// ⚠️ False for a moment after an agent starts, before its sidecar has
    /// connected.
    agent_present: bool,

    /// No agent here yet, and the CLI started in it is asking the person a
    /// question before it will start -- a folder trust box, a sandbox setup,
    /// an update offer -- as its plugin declares (`Plugin.StartupSays.blocks`,
    /// task 1746). **The answer is the person's**: nothing is typed into it,
    /// and nobody should answer it for them. Ask them to. **No default**, on
    /// `agent_present`'s terms.
    startup_question: bool,

    /// The agent that was in this terminal has left it (task 1802,
    /// `Bus.Entry.left`): `failed` when it ended with an error, `unknown`
    /// when its connection and its program went and nothing said why. Null
    /// when nothing is known to have left. `agent` keeps what the hooks
    /// last said -- `in_turn`, for one ended in the middle of a turn -- so
    /// this is the field that says it is over. **No default**, on
    /// `agent_present`'s terms.
    left: ?Bus.Left.Why,
    /// What its processes hold (task 1993), and the lines drawn for it.
    /// Null when there is no reading of it -- not started, or a platform
    /// that does not read one -- and then left out of the reply entirely.
    /// **No default**, on `agent_present`'s terms: a describer that forgot
    /// it would be a pane that looks unmeasured.
    resources: ?Resources,
};

/// One pane's reading (task 1993): `terminal_list` and `me`.
pub const Resources = struct {
    /// Its processes, summed, and the name holding the most. A value, so
    /// the name travels with it and nothing points into the sampler's.
    usage: ledger.Usage,
    /// As the supervisor drew them; left out when there are none.
    limits: rpc.limits.Limits,
};

/// A terminal's agent state, as `terminal_list` and `terminal_turn` show it.
pub const AgentView = struct {
    agent: Bus.Agent,
    /// How long it has been in `agent.state`. Null when nothing has said
    /// anything, so there is no state to have been in.
    since_ms: ?u64,
    /// When it entered that state, and when it was last heard from, on the
    /// clock `terminal_answer_prompt` checks them against. Moments, where
    /// `since_ms` is a length of time. Null with `since_ms`.
    state_at_ms: ?u64,
    event_at_ms: ?u64,
    /// How long `agent.tools` has been what it is -- something running, or
    /// nothing -- as `since_ms` is for the state (task 1625). Null when the
    /// agent does not report its tools.
    tool_for_ms: ?u64,
    /// How long ago `agent.context` was said (task 1779). Null when nothing
    /// has said it, or where the caller has no clock reading to give.
    context_age_ms: ?u64,

    /// A terminal whose agent has never said anything through hooks.
    pub const none: AgentView = .{ .agent = .none, .since_ms = null, .state_at_ms = null, .event_at_ms = null, .tool_for_ms = null, .context_age_ms = null };
};

/// What `terminal_turn` answers.
pub const TurnView = struct {
    id: Bus.Id,
    agent: Bus.Agent,
    /// Null when the terminal has not finished a turn Polter heard about.
    turn: ?Text,
    /// How long ago that turn ended.
    ago_ms: u64,
    /// The tool call waiting for approval, every field of it, while the
    /// terminal waits on one (task 1651). Null otherwise -- and for a CLI
    /// whose hook does not send the call.
    pending_tool: ?Bus.PendingTool,
    /// The bus's clock when this was asked, for `pending_tool`'s age.
    now_ms: u64,

    pub const Text = struct {
        text: []const u8,
        /// The answer's length before it was cut; more than `text.len`
        /// when it was.
        text_bytes: u64,
        at_ms: u64,
        session_id: Bus.Small(96),
    };
};

/// What became of the watch a terminal was opened with. See `Response.opened`.
pub const OpenedWatch = union(enum) {
    /// No watch was asked for.
    not_asked,
    /// Asked for, and the terminal is being minded.
    watching,
    /// Asked for, and it will be applied once the terminal has appeared --
    /// `role_launch`, whose watch `PersonaStore.claimStanding` applies when
    /// the launched agent connects. Not being minded yet.
    later,
    /// Could not be found out: the host did not answer about this terminal.
    unknown,
    /// Asked for and not done, and why. The terminal is open all the same.
    refused: []const u8,
};

pub const Response = union(enum) {
    ok,
    me: TerminalInfo,
    terminals: []const TerminalInfo,
    text: []const u8,

    /// A JSON document built by the host, carried as it is under `result`.
    ///
    /// For answers whose shape belongs to somebody else -- the role library
    /// is `personas.json`'s shape, a CLI's inventory is its adapter's -- so
    /// that this file does not keep a second copy of either to drift.
    json: []const u8,

    /// Which tools this terminal may see, and the version of that answer.
    ///
    /// Names, not definitions: the sidecar already holds the descriptions
    /// and schemas, which are tens of kilobytes and do not change. Sending
    /// them over the socket on every `tools/list` would be paying for the
    /// same bytes forever to learn one thing.
    /// What a slot process is told: whether this terminal's persona wants
    /// it, and the version that answer belongs to.
    ///
    /// `timeout` distinguishes "the wait ran out with nothing changed" from
    /// "here is a new answer". They are not the same thing: one means keep
    /// what you have and ask again, the other means look at `wanted`. And
    /// the connection stays open either way -- closing it would be
    /// indistinguishable, from the slot's side, from a handshake that
    /// failed, which is the one condition that makes it pass the upstream
    /// through whole.
    persona_slot: struct {
        wanted: bool,
        epoch: u64,
        timeout: bool = false,
    },

    persona_face: struct {
        tools: []const []const u8,

        /// Bumped by any change to this terminal's effective set. A caller
        /// that has seen a higher one has already been told.
        epoch: u64,
    },
    /// What `terminal_capabilities` answers. See `rpc.CapabilitiesView`;
    /// the JSON is written out below by hand so that every absent answer is
    /// a `null` the reader can see, never a field that is simply missing.
    capabilities: rpc.CapabilitiesView,

    skill: struct { name: []const u8, body: []const u8 },
    messages: struct {
        lines: []const rpc.ChatLine,

        /// Whether the reply was cut short by the size budget.
        ///
        /// Without this a capped batch is indistinguishable from the end
        /// of the conversation, and a reader stops one screenful in
        /// believing it has everything -- which is exactly what happened.
        more: bool = false,

        /// What to pass as `since` on the next `group_read` of this group.
        ///
        /// **The sequence number of the last line in this reply**, so the
        /// next call starts at the one after it. Carried rather than left to
        /// be worked out, because working it out is where it went wrong:
        /// `since` is exclusive, a reader that treated it as inclusive lost
        /// the message on the boundary every time it paged, and the one it
        /// lost was the one saying a tree had been given up.
        ///
        /// Zero only when the reply is empty and the caller passed nothing.
        next: u64 = 0,
    },
    groups: []const rpc.ChatGroupInfo,

    /// A group listing that is not the whole truth: the logs are closed, so
    /// what is on disk is not in it. `warning` says why. A separate case, not
    /// a field on `groups`, so that the ordinary listing stays what it was.
    groups_noted: struct {
        groups: []const rpc.ChatGroupInfo,
        warning: []const u8,
    },
    members: []const rpc.ChatMember,
    plugins: []const rpc.PluginView,
    actions: []const rpc.actions.Entry,

    /// The key vocabulary: what may go before the `+` and what may go
    /// after it. Two lists rather than the cross product, which would be
    /// thousands of lines saying nothing.
    keys: struct {
        modifiers: []const []const u8,
        names: []const []const u8,
    },
    opened: struct {
        /// Null when the runtime has not made it yet. Not an error: the
        /// terminal is coming and `terminal_list` will have it.
        id: ?Bus.Id,

        /// What became of a watch. No default, and no catch-all: every place
        /// that answers with a terminal picks one, and a missing one does not
        /// compile. It replaced a `?bool` + `?[]const u8` pair in which
        /// `false` meant "not asked", "asked and refused" and -- for a split,
        /// whose terminal does not exist yet -- "asked and silently skipped",
        /// with nothing in the reply to tell them apart (issue #17).
        watch: OpenedWatch,

        /// Where `terminal_open` or `role_launch` put it. Nullable because
        /// the field predates `role_launch` taking a placement; both fill it
        /// now.
        placed: ?rpc.Placed,

        /// The caller's worker pane `auto` looked at and did not use, and
        /// why (`rpc.PassedOver`). No default: both replies that carry a
        /// terminal pass on what they were given.
        passed_over: ?rpc.PassedOver,

        /// The worktree asked for (task 1702). Null is "none was asked
        /// for", so it is left out of the reply.
        worktree: ?rpc.OpenedWorktree = null,

        /// A suggestion about where it went: a worker launched `here` beside
        /// the stack it would otherwise have joined (task 1958,
        /// `rpc.hereBesideStack`). Null is nothing to say, and is left out.
        note: ?[]const u8 = null,

        /// The group a launched worker is put in once its agent is heard
        /// (task 1971, `rpc.Opened.joins`), and why it is put in none when
        /// the caller might have expected one. Null is left out.
        joins: ?[]const u8 = null,
        join_note: ?[]const u8 = null,

        /// What became of the `limits` the call asked for (task 1993):
        /// "set", "pending" (the terminal is not there yet and takes them
        /// when it appears), or why not. Null when none were asked for.
        limits: ?[]const u8 = null,
    },
    /// A task's number, answering `task_create`.
    task: u64,

    tasks: struct {
        rows: []const rpc.TaskView,

        /// Whether the walk stopped for room rather than for rows -- the
        /// same flag `messages` and `task_events` carry, and here for the
        /// same reason: a page cut short by a limit is otherwise
        /// indistinguishable from the end of the panel.
        more: bool = false,

        /// Work a worker says it finished and nobody has closed, counted
        /// over the whole group. **Always written, and never narrowed by
        /// `state`/`match`/`before`**, because the number is the one thing
        /// a supervisor acts on and a page is not allowed to hide it.
        done_unclosed: usize = 0,
    },

    /// What happened to a panel, answering `task_history`.
    task_events: struct {
        events: []const rpc.TaskEvent,

        /// Whether there is older still to ask for -- the same flag
        /// `messages` carries, for the same reason: a page cut short by
        /// the budget is otherwise indistinguishable from the beginning
        /// of the record.
        more: bool = false,
    },

    /// A group post that named somebody: where it landed, whether it was
    /// cut, and one row per name saying whether that terminal was typed into.
    /// See `rpc.MentionRow`. A post that named nobody still answers `ok` or
    /// `text`, exactly as before.
    posted: struct {
        seq: u64,
        cut: ?Chat.Kept,
        deliveries: []const rpc.MentionRow,
    },

    /// What `terminal_turn` answers.
    turn: TurnView,

    failed: struct { code: []const u8, message: []const u8 },
};

/// Write one response as a single line, newline included.
pub fn writeResponse(writer: *std.Io.Writer, res: Response) std.Io.Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = writer, .options = .{} };

    try s.beginObject();
    switch (res) {
        .ok => {
            try s.objectField("ok");
            try s.write(true);
        },
        .me => |info| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("me");
            try writeTerminal(&s, info);
        },
        .terminals => |list| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("terminals");
            try s.beginArray();
            for (list) |info| try writeTerminal(&s, info);
            try s.endArray();
        },
        .text => |t| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("text");
            try s.write(t);
        },
        .json => |raw| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("result");
            try s.beginWriteRaw();
            try writeRawOnOneLine(s.writer, raw);
            s.endWriteRaw();
        },
        .persona_slot => |v| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("wanted");
            try s.write(v.wanted);
            try s.objectField("epoch");
            try s.write(v.epoch);
            if (v.timeout) {
                try s.objectField("timeout");
                try s.write(true);
            }
        },
        .persona_face => |f| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("tools");
            try s.beginArray();
            for (f.tools) |name| try s.write(name);
            try s.endArray();
            try s.objectField("epoch");
            try s.write(f.epoch);
        },
        .capabilities => |c| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("capabilities");
            try writeCapabilities(&s, c);
        },
        .turn => |t| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("id");
            try writeId(&s, t.id);
            try s.objectField("agent");
            try writeAgent(&s, .{ .agent = t.agent, .since_ms = null, .state_at_ms = null, .event_at_ms = null, .tool_for_ms = null, .context_age_ms = null });

            // `null` rather than absent: this tool was asked for exactly
            // this, and "there is none" is its answer.
            try s.objectField("turn");
            if (t.turn) |turn| {
                try s.beginObject();
                try s.objectField("ended_ms_ago");
                try s.write(t.ago_ms);
                try s.objectField("session_id");
                try s.write(turn.session_id.get());
                try s.objectField("text");
                try s.write(turn.text);
                try s.objectField("text_bytes");
                try s.write(turn.text_bytes);
                // Said, not left to arithmetic: an answer that stops short
                // reads as the agent having stopped short.
                try s.objectField("truncated");
                try s.write(turn.text_bytes > turn.text.len);
                try s.endObject();
            } else {
                try s.write(null);
            }

            // `null` rather than absent, on `turn`'s terms (task 1651).
            try s.objectField("pending_tool");
            if (t.pending_tool) |p| {
                try s.beginObject();
                try s.objectField("name");
                try s.write(p.name);
                try s.objectField("asked_ms_ago");
                try s.write(t.now_ms -| p.at_ms);
                try s.objectField("input");
                try s.write(p.input);
                try s.objectField("input_bytes");
                try s.write(p.input_bytes);
                // Said, not left to arithmetic, as for `turn`: a cut input
                // is no longer JSON, and the part that is missing may be
                // the part that matters.
                try s.objectField("truncated");
                try s.write(p.input_bytes > p.input.len);
                try s.endObject();
            } else {
                try s.write(null);
            }
        },
        .skill => |k| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("name");
            try s.write(k.name);
            try s.objectField("body");
            try s.write(k.body);
        },
        .members => |list| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("members");
            try s.beginArray();
            for (list) |m| {
                try s.beginObject();
                try s.objectField("id");
                try writeId(&s, m.id);
                try s.objectField("title");
                try s.write(m.title);
                try s.endObject();
            }
            try s.endArray();
        },

        .groups => |list| try writeGroups(&s, list),
        .groups_noted => |v| {
            try writeGroups(&s, v.groups);

            // Beside the list it qualifies and named for what it is: the
            // list is *not* the whole truth, and a reader who takes it for
            // the whole truth is the one this field exists for.
            try s.objectField("warning");
            try s.write(v.warning);
        },
        .messages => |v| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("more");
            try s.write(v.more);

            // **Written even when it is zero.** A field that appears only
            // sometimes is a field a reader learns to do without, and this
            // one is the whole of how a caller pages without losing the
            // message on the boundary.
            try s.objectField("next");
            try s.write(v.next);

            try s.objectField("messages");
            try s.beginArray();
            for (v.lines) |m| {
                try s.beginObject();
                try s.objectField("seq");
                try s.write(m.seq);

                // Both readings of a conversation come out in this one
                // shape, so a reader needs one parser: `group_read` fills
                // in `seq` and `group_history` fills in `log_seq`, and
                // each writes zero where it has nothing to say.
                try s.objectField("log_seq");
                try s.write(m.log_seq);
                try s.objectField("from");
                try writeId(&s, m.from);
                try s.objectField("author");
                try s.write(m.author);
                try s.objectField("at_ms");
                try s.write(m.at_ms);
                try s.objectField("summary");
                try s.write(m.summary);
                // 0 is the public channel, else a task's number: a reader
                // that sees every channel needs it to answer in the right one.
                try s.objectField("channel");
                try s.write(m.channel);
                try s.objectField("text");
                try s.write(m.text);
                try s.endObject();
            }
            try s.endArray();
        },
        .task_events => |v| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("more");
            try s.write(v.more);
            try s.objectField("events");
            try s.beginArray();
            for (v.events) |e| {
                try s.beginObject();
                try s.objectField("seq");
                try s.write(e.seq);
                try s.objectField("at_ms");
                try s.write(e.at_ms);
                try s.objectField("op");
                try s.write(e.op);
                try s.objectField("task");
                try s.write(e.task);
                try s.objectField("title");
                try s.write(e.title);
                try s.objectField("owner");
                try writeId(&s, e.owner);
                try s.objectField("state");
                try s.write(e.state);
                try s.objectField("progress");
                try s.write(e.progress);
                if (e.reowned) |r| {
                    try s.objectField("from");
                    try writeId(&s, r.from);
                    try s.objectField("via");
                    try s.write(r.via);
                }
                try s.endObject();
            }
            try s.endArray();
        },
        .plugins => |list| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("plugins");
            try s.beginArray();
            for (list) |v| try writePlugin(&s, v);
            try s.endArray();
        },
        .opened => |v| {
            try s.objectField("ok");
            try s.write(true);

            // Present only when there is one. An `id: null` would read as
            // "the terminal has no id", when what happened is that it does
            // not exist yet.
            if (v.id) |id| {
                try s.objectField("id");
                try writeId(&s, id);
            }

            // `watch` names the case outright; `watching` and `watch_failed`
            // are the older pair, still written for callers that read them.
            // ⚠️ Every case writes its own reason out -- this is the layer
            // that could fold `refused` back into a bare `watching: false`,
            // and a test holds each case to the text it must carry.
            try s.objectField("watch");
            try s.write(@tagName(v.watch));
            switch (v.watch) {
                .not_asked => {
                    try s.objectField("watching");
                    try s.write(false);
                },
                .watching => {
                    try s.objectField("watching");
                    try s.write(true);
                },
                // Not known to be minded or not yet: left out, as `id` is.
                .later, .unknown => {},
                .refused => |why| {
                    try s.objectField("watching");
                    try s.write(false);
                    try s.objectField("watch_failed");
                    try s.write(why);
                },
            }

            if (v.placed) |placed| {
                try s.objectField("placed");
                try s.write(@tagName(placed));
                switch (placed) {
                    // Its terminal does not exist yet, which is why there is
                    // no `id` -- said, rather than left to be inferred.
                    .split, .stack => {
                        try s.objectField("pending");
                        try s.write(true);
                    },
                    .tab => |why| if (why != .asked) {
                        try s.objectField("fallback");
                        try s.write(@tagName(why));
                        try s.objectField("fallback_kind");
                        try s.write(@tagName(why.kind()));
                    },
                    // No terminal was opened, and why that one was used.
                    .reused => |why| {
                        try s.objectField("reused");
                        try s.write(@tagName(why));
                    },
                }
            }

            // Only when one was passed over: absent is "none of the caller's
            // panes was in the running", which is most replies.
            if (v.passed_over) |over| {
                try s.objectField("passed_over");
                try s.beginObject();
                try s.objectField("id");
                try writeId(&s, over.id);
                try s.objectField("why");
                try s.write(@tagName(over.why));
                try s.endObject();
            }

            if (v.worktree) |w| try writeOpenedWorktree(&s, w);

            if (v.note) |note| {
                try s.objectField("note");
                try s.write(note);
            }
            if (v.joins) |g| {
                try s.objectField("joins");
                try s.write(g);
            }
            if (v.join_note) |n| {
                try s.objectField("join_note");
                try s.write(n);
            }
            if (v.limits) |l| {
                try s.objectField("limits");
                try s.write(l);
            }
        },
        .actions => |list| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("actions");
            try s.beginArray();
            for (list) |a| {
                try s.beginObject();
                try s.objectField("name");
                try s.write(a.name);

                // Only when it is true. There are 278 of these and most
                // take nothing, so writing `false` 250 times would be a
                // quarter of the reply saying nothing.
                if (a.takes_value) {
                    try s.objectField("takes_value");
                    try s.write(true);
                }

                // The mirror of the line above, and sparse for the mirror
                // reason: fifteen of these are refused at the caller's own
                // terminal and the rest are not, so the fifteen are what
                // is worth saying. Present-and-false rather than
                // present-and-true because the absent case has to be the
                // permissive one -- a reader that does not know this key
                // must not read its absence as a refusal.
                if (!a.self_safe) {
                    try s.objectField("self_safe");
                    try s.write(false);
                }
                try s.endObject();
            }
            try s.endArray();
        },
        .keys => |v| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("modifiers");
            try s.write(v.modifiers);
            try s.objectField("keys");
            try s.write(v.names);
        },
        .task => |id| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("task");
            try s.write(id);
        },
        .tasks => |page| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("more");
            try s.write(page.more);

            // Before the rows, and never filtered: a reader checks it
            // first and then reads. Zero is written rather than left out
            // -- an absent field would have to be read as "none" by
            // guessing, and that is the same shape as `seats: []`.
            try s.objectField("done_unclosed");
            try s.write(page.done_unclosed);
            try s.objectField("tasks");
            try s.beginArray();
            for (page.rows) |t| {
                try s.beginObject();
                try s.objectField("task");
                try s.write(t.id);
                try s.objectField("title");
                try s.write(t.title);

                // Always written, `0x0…0` and all: an absent owner would
                // have a reader guess whether the field was dropped or
                // nobody is on it, and "nobody is on it" is the one a
                // supervisor has to notice.
                try s.objectField("owner");
                try writeId(&s, t.owner);
                try s.objectField("state");
                try s.write(t.state);
                try s.objectField("progress");
                try s.write(t.progress);

                // Always written, `unset` included, for the reason the owner
                // is: a reader that sees no field has to guess whether it was
                // dropped or the task predates it, and "predates it" is the
                // one worth noticing -- it is the set somebody has to go back
                // and sort.
                try s.objectField("kind");
                try s.write(t.kind);

                // Always written, `[]` for a task with no squad (task 2488).
                try s.objectField("seats");
                try s.beginArray();
                for (t.seats) |seat| {
                    try s.beginObject();
                    try s.objectField("alias");
                    try s.write(seat.alias);
                    try s.objectField("role");
                    try s.write(seat.role);
                    try s.objectField("slot");
                    try s.write(seat.slot);
                    try s.objectField("terminal");
                    try writeId(&s, seat.id);
                    try s.objectField("session");
                    try s.write(seat.session);
                    try s.objectField("lead");
                    try s.write(seat.lead);
                    try s.objectField("held");
                    try s.write(seat.held);
                    try s.endObject();
                }
                try s.endArray();
                try s.endObject();
            }
            try s.endArray();
        },
        .posted => |v| {
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("seq");
            try s.write(v.seq);

            // **Always written**, null when nothing was cut, so a reader
            // checks one field rather than learning that its absence means
            // something.
            try s.objectField("cut");
            if (v.cut) |c| {
                try s.beginObject();
                try s.objectField("given");
                try s.write(c.given);
                try s.objectField("kept");
                try s.write(c.kept);
                try s.endObject();
            } else try s.write(null);

            // **Counted where nobody can miss it** (#60). `ok` says the post
            // is in the group; whether everyone named was typed into is a
            // different question, and an author that did not read every row
            // took the first answer for the second. Zero is written too, so
            // its absence is never what says "all delivered".
            var undelivered: usize = 0;
            for (v.deliveries) |row| {
                if (row.code != null) undelivered += 1;
            }
            try s.objectField("undelivered");
            try s.write(undelivered);

            try s.objectField("deliveries");
            try s.beginArray();
            for (v.deliveries) |row| {
                try s.beginObject();
                try s.objectField("id");
                try writeId(&s, row.id);
                try s.objectField("to");
                if (row.to) |to| try writeId(&s, to) else try s.write(null);
                try s.objectField("rewritten");
                try s.write(row.rewritten);
                try s.objectField("delivered");
                try s.write(row.code == null);
                try s.objectField("code");
                try s.write(row.code);
                try s.objectField("message");
                try s.write(row.message);
                try s.objectField("retry");
                if (row.retry) |r| {
                    try s.beginObject();
                    try s.objectField("attempts");
                    try s.write(r.attempts);
                    try s.objectField("every_ms");
                    try s.write(r.every_ms);
                    try s.endObject();
                } else try s.write(null);
                try s.endObject();
            }
            try s.endArray();
        },
        .failed => |f| {
            try s.objectField("ok");
            try s.write(false);
            try s.objectField("code");
            try s.write(f.code);
            try s.objectField("message");
            try s.write(f.message);
        },
    }
    try s.endObject();
    try writer.writeByte('\n');
}

/// JSON somebody else built, written without its line breaks.
///
/// **The newline is the frame, so nothing inside an answer may be one.**
/// Everything else in `writeResponse` goes through `std.json.Stringify`,
/// which escapes a line break inside a string and writes none between
/// tokens. This is the one place bytes go out as they came -- from a host,
/// or from a file a host wrote -- and both hosts write a screenshot's
/// sidecar indented. Handed on whole, the reader took the first line of it
/// as the answer and every later call on that connection got the next line
/// of the file instead of its own reply: off by a dozen answers, for good.
///
/// Dropped rather than escaped: JSON allows a raw CR or LF only between
/// tokens, where it means nothing, so the value that arrives is the value
/// that was sent. Text that is not JSON still comes out as one line -- wrong
/// for that one answer, and the next one is read from where it starts.
fn writeRawOnOneLine(writer: *std.Io.Writer, raw: []const u8) std.Io.Writer.Error!void {
    var rest = raw;
    while (std.mem.indexOfAny(u8, rest, "\r\n")) |i| {
        try writer.writeAll(rest[0..i]);
        rest = rest[i + 1 ..];
    }
    try writer.writeAll(rest);
}

/// Ids go out as the same `0x…` text the host puts in the environment, so
/// what an agent reads from `GHOSTTY_SURFACE_ID` and what it sees here are
/// the same string. A JSON number would also lose precision in clients that
/// treat every number as a double.
/// `used` is the first field and always there: the one a caller must not
/// skip, because `false` is a terminal that is not isolated (§4.3-3).
fn writeOpenedWorktree(s: *std.json.Stringify, w: rpc.OpenedWorktree) std.Io.Writer.Error!void {
    try s.objectField("worktree");
    try s.beginObject();
    switch (w) {
        .used => |u| {
            try s.objectField("used");
            try s.write(true);
            try s.objectField("name");
            try s.write(u.entry.name);
            try s.objectField("path");
            try s.write(u.entry.path);
            try s.objectField("branch");
            try s.write(u.entry.branch);
            try s.objectField("base");
            try s.write(u.entry.base);
            try s.objectField("repo");
            try s.write(u.entry.repo);
            try s.objectField("reused");
            try s.write(u.reused);
            if (u.entry.kind == .task) if (u.entry.task) |t| {
                try s.objectField("task");
                try s.write(t);
            };
            if (u.note.len > 0) {
                try s.objectField("note");
                try s.write(u.note);
            }
        },
        .not_git => |n| {
            try s.objectField("used");
            try s.write(false);
            try s.objectField("name");
            try s.write(n.name);
            try s.objectField("dir");
            try s.write(n.dir);
            try s.objectField("reason");
            try s.write("not_a_git_repo");
            try s.objectField("note");
            try s.write(n.note);
        },
    }
    try s.endObject();
}

fn writeId(s: *std.json.Stringify, id: Bus.Id) std.Io.Writer.Error!void {
    var buf: [18]u8 = undefined;
    try s.write(std.fmt.bufPrint(&buf, "0x{x:0>16}", .{id}) catch unreachable);
}

fn writeCapabilities(s: *std.json.Stringify, c: rpc.CapabilitiesView) std.Io.Writer.Error!void {
    const p = c.persona;
    try s.beginObject();
    try s.objectField("id");
    try writeId(s, c.id);

    try s.objectField("role");
    if (p.role) |r| {
        try s.beginObject();
        try s.objectField("key");
        try s.write(r.key);
        try s.objectField("name");
        try s.write(r.name);
        try s.objectField("deviated");
        try s.write(r.deviated);
        try s.objectField("builtin");
        try s.write(r.builtin);
        try s.endObject();
    } else try s.write(null);

    try s.objectField("started");
    try s.write(@tagName(p.started));

    try s.objectField("cli");
    if (p.cli) |cli| {
        try s.beginObject();
        try s.objectField("key");
        try s.write(cli.key);
        try s.objectField("role");
        try s.write(cli.role);
        try s.objectField("model");
        try s.write(cli.model);
        try s.objectField("args");
        try s.write(cli.args);
        try s.objectField("inventory");
        try s.write(@tagName(cli.inventory));
        try s.objectField("refreshing");
        try s.write(cli.refreshing);
        try s.objectField("error");
        try s.write(cli.@"error");
        try s.objectField("skills");
        try writeSplit(s, cli.skills);
        try s.objectField("mcp");
        try writeSplit(s, cli.mcp);
        try s.endObject();
    } else try s.write(null);

    try s.objectField("polter");
    try s.beginObject();
    try s.objectField("tools");
    try s.write(c.tools);
    try s.objectField("unfiltered");
    try s.write(p.unfiltered);
    try s.objectField("skills");
    try s.write(p.skills);
    try s.objectField("slots");
    try s.write(p.slots);
    try s.objectField("epoch");
    try s.write(p.epoch);
    try s.endObject();

    // What a launch will give this terminal once its agent connects, and
    // has not yet. Null when nothing is waiting.
    try s.objectField("pending_standing");
    if (p.pending_standing) |ps| {
        try s.beginObject();
        try s.objectField("supervisor");
        try s.write(ps.want.supervisor);
        try s.objectField("may_authorise");
        try s.write(ps.want.may_authorise);
        try s.objectField("shielded");
        try s.write(ps.want.shielded);
        try s.objectField("watch");
        try s.write(ps.want.watch);
        try s.objectField("quiet_ms");
        try s.write(ps.want.quiet_ms);
        try s.objectField("expires_in_ms");
        try s.write(ps.expires_in_ms);
        try s.endObject();
    } else try s.write(null);

    try s.objectField("standing");
    try s.beginObject();
    try s.objectField("supervisor");
    try s.write(c.standing.supervisor);
    try s.objectField("watched_by");
    if (c.standing.watched_by) |w| try writeId(s, w) else try s.write(null);
    try s.objectField("may_authorise");
    try s.write(c.standing.may_authorise);
    try s.objectField("shielded");
    try s.write(c.standing.shielded);
    try s.objectField("held");
    try s.write(c.standing.held);
    try s.endObject();

    try s.objectField("agent_present");
    try s.write(c.agent_present);
    try s.endObject();
}

fn writeSplit(s: *std.json.Stringify, split: ?rpc.persona.Capabilities.Split) std.Io.Writer.Error!void {
    const v = split orelse return s.write(null);
    try s.beginObject();
    try s.objectField("kept");
    try s.write(v.kept);
    try s.objectField("off");
    try s.write(v.off);
    try s.endObject();
}

fn writePlugin(s: *std.json.Stringify, v: rpc.PluginView) std.Io.Writer.Error!void {
    try s.beginObject();

    try s.objectField("key");
    try s.write(v.key);
    try s.objectField("name");
    try s.write(v.name);
    try s.objectField("enabled");
    try s.write(v.enabled);
    if (v.stray) {
        try s.objectField("stray");
        try s.write(true);
    }

    // Written back exactly as the manifest declared it, so an agent can
    // tell the user what it is about to switch on rather than describing
    // it from memory.
    try s.objectField("wants");
    try s.beginObject();
    try s.objectField("events");
    try s.beginArray();
    for (v.events) |e| try s.write(e);
    try s.endArray();
    try s.objectField("calls");
    try s.beginArray();
    for (v.calls) |c| try s.write(c);
    try s.endArray();
    try s.objectField("groups");
    try s.beginArray();
    for (v.groups) |g| try s.write(g);
    try s.endArray();
    try s.objectField("network");
    try s.write(v.network);
    try s.objectField("exec");
    try s.beginArray();
    for (v.exec) |e| try s.write(e);
    try s.endArray();
    try s.endObject();

    try s.objectField("params");
    try s.beginArray();
    for (v.params) |p| {
        try s.beginObject();
        try s.objectField("name");
        try s.write(p.name);
        try s.objectField("title");
        try s.write(p.title);
        try s.objectField("required");
        try s.write(p.required);
        try s.objectField("secret");
        try s.write(p.secret);

        try s.objectField("choices");
        try s.beginArray();
        for (p.choices) |c| try s.write(c);
        try s.endArray();

        // `holds` always: it is what says whether a value is there at all,
        // and it is what makes saying nothing about the value itself cost
        // nobody anything they needed.
        try s.objectField("holds");
        try s.write(p.holds);

        // `shown` only when there is something it is safe to show. An empty
        // field would invite the question of what it would have said.
        if (p.shown.len > 0) {
            try s.objectField("shown");
            try s.write(p.shown);
        }
        if (p.undeclared) {
            try s.objectField("undeclared");
            try s.write(true);
        }
        try s.endObject();
    }
    try s.endArray();

    // Left out entirely rather than sent as zero, the same rule `quiet_ms`
    // follows: absent reads as "not being measured", where `0` reads as
    // "measured, and it is zero right now". A plugin that is not running
    // has no cursor, and claiming it is at zero would say it had archived
    // nothing when it may have archived everything.
    if (v.state.len > 0) {
        try s.objectField("state");
        try s.write(v.state);
        try s.objectField("cursor");
        try s.write(v.cursor);
        try s.objectField("failures");
        try s.write(v.failures);
        try s.objectField("restart_pending");
        try s.write(v.restart_pending);
    }
    if (v.note.len > 0) {
        try s.objectField("note");
        try s.write(v.note);
    }
    if (v.note_say) |say| {
        try s.objectField("note_say");
        try s.beginObject();
        try s.objectField("key");
        try s.write(@tagName(say.key));
        try s.objectField("template");
        try s.write(say.template);
        try s.objectField("args");
        try s.beginArray();
        for (say.args) |arg| try s.write(arg);
        try s.endArray();
        try s.endObject();
    }

    try s.endObject();
}

fn writeTerminal(s: *std.json.Stringify, info: TerminalInfo) std.Io.Writer.Error!void {
    try s.beginObject();

    try s.objectField("id");
    try writeId(s, info.id);

    try s.objectField("role");
    try s.write(@tagName(info.role));
    try s.objectField("duty");
    try s.write(@tagName(info.duty));
    try s.objectField("held");
    try s.write(info.held);
    try s.objectField("shielded");
    try s.write(info.shielded);
    try s.objectField("color");
    try s.write(info.color.name());
    try s.objectField("workers");
    try s.write(@tagName(info.workers));
    try s.objectField("watching");
    try s.write(info.watching);

    try s.objectField("cwd");
    try s.write(info.cwd);
    try s.objectField("title");
    try s.write(info.title);

    // Only when it stands in one: most terminals do not.
    if (info.worktree) |w| {
        try s.objectField("worktree");
        try s.beginObject();
        try s.objectField("name");
        try s.write(w.name);
        try s.objectField("branch");
        try s.write(w.branch);
        try s.objectField("path");
        try s.write(w.path);
        try s.endObject();
        // The task whose tree it is, so a supervisor sees whose terminal
        // stands in which task without reading paths.
        if (w.task) |t| {
            try s.objectField("worktree_task");
            try s.write(t);
        }
    }

    // Left out entirely rather than sent as null. A field that is absent
    // reads as "not measured"; a field that is present and null invites
    // the reader to treat it as a number it can compare against.
    if (info.quiet_ms) |ms| {
        try s.objectField("quiet_ms");
        try s.write(ms);
    }
    if (info.rounds) |r| {
        try s.objectField("rounds");
        try s.write(r);
    }
    if (info.sampling) |state| {
        try s.objectField("sampling");
        try s.write(@tagName(state));
    }
    if (info.call_silent_ms) |ms| {
        try s.objectField("call_silent_ms");
        try s.write(ms);
    }

    // Same reason as `quiet_ms`/`rounds` above: absent means "nobody said",
    // and a present `null` would invite a reader to compare against it.
    // `TerminalInfo.window`/`.tab` document that contract; this function
    // is what has to keep it, and until task 650 it silently did not --
    // `rpc.zig`'s tests check the in-memory `Response.terminals[n].window`,
    // which `describe`/the `place.window`/`place.tab` assignment already
    // got right, so nothing exercised the one function that turns that
    // struct into the bytes an agent actually reads. A Windows host that
    // wrote real window/tab keys and a `terminal_list` caller that saw
    // neither were both correct, about two different layers.
    if (info.window) |w| {
        try s.objectField("window");
        try s.write(w);
    }
    if (info.tab) |t| {
        try s.objectField("tab");
        try s.write(t);
    }
    if (info.tab_index) |i| {
        try s.objectField("tab_index");
        try s.write(i);
    }
    if (info.tab_title) |t| {
        try s.objectField("tab_title");
        try s.write(t);
    }

    try s.objectField("agent");
    try writeAgent(s, info.agent);
    try s.objectField("agent_present");
    try s.write(info.agent_present);
    // Always written, as `agent_present` is (task 3137): a reader that finds
    // it absent is reading a Polter from before a closed terminal was told
    // apart from one nobody can see, and defaulting it either way would be
    // that reader inventing the answer this field exists to give.
    try s.objectField("shown");
    try s.write(info.shown);
    // Always written, as `agent_present` is: a reader that finds it absent
    // is reading a Polter from before it was said (task 1746).
    try s.objectField("startup_question");
    try s.write(info.startup_question);
    // Always written, `null` included: absent is a Polter from before it
    // was said (task 1802).
    try s.objectField("left");
    if (info.left) |why| try s.write(@tagName(why)) else try s.write(null);

    // Only `me` carries it, and then all three are written -- `started_for`
    // as a `null` the reader can see when there is none.
    if (info.membership) |m| {
        try s.objectField("groups");
        try s.write(m.groups);
        try s.objectField("supervisor_of");
        try s.write(m.supervisor_of);
        try s.objectField("started_for");
        try s.write(m.started_for);
        try s.objectField("projects");
        try s.beginArray();
        for (m.projects) |p| {
            try s.beginObject();
            try s.objectField("group");
            try s.write(p.group);
            try s.objectField("tie");
            try s.write(@tagName(p.tie));
            // A `null` the reader can see, like `started_for`: "has none"
            // is said, with the reason beside it.
            try s.objectField("project");
            try s.write(p.project);
            try s.objectField("why");
            try s.write(@tagName(p.why));
            try s.endObject();
        }
        try s.endArray();
    }

    if (info.resources) |r| try writeResources(s, r);

    try s.endObject();
}

fn writeResources(s: *std.json.Stringify, r: Resources) std.Io.Writer.Error!void {
    try s.objectField("resources");
    try s.beginObject();
    try s.objectField("mem");
    try s.write(r.usage.mem);
    try s.objectField("procs");
    try s.write(r.usage.procs);
    if (r.usage.top_len > 0) {
        try s.objectField("top");
        try s.beginObject();
        try s.objectField("name");
        try s.write(r.usage.topName());
        try s.objectField("count");
        try s.write(r.usage.top_count);
        try s.objectField("mem");
        try s.write(r.usage.top_mem);
        try s.endObject();
    }
    // In the words they were drawn in ("8G", "40%"), so a supervisor reads
    // back what it wrote.
    if (!r.limits.isEmpty()) {
        try s.objectField("limits");
        try s.beginObject();
        inline for (.{ "memory", "processes" }) |name| {
            const m = @field(r.limits, name);
            if (!m.isEmpty()) {
                try s.objectField(name);
                try s.beginObject();
                if (m.warn_len > 0) {
                    try s.objectField("warn");
                    try s.beginArray();
                    for (m.warns()) |w| try writeLimitValue(s, w);
                    try s.endArray();
                }
                if (m.kill) |k| {
                    try s.objectField("kill");
                    try writeLimitValue(s, k);
                }
                try s.objectField("for");
                var buf: [16]u8 = undefined;
                try s.write(std.fmt.bufPrint(&buf, "{d}s", .{m.for_ms / 1000}) catch unreachable);
                try s.endObject();
            }
        }
        try s.objectField("warn_tells_supervisor");
        try s.write(r.limits.warn_tells_supervisor);
        try s.endObject();
    }
    try s.endObject();
}

fn writeLimitValue(s: *std.json.Stringify, v: rpc.limits.Value) std.Io.Writer.Error!void {
    var buf: [32]u8 = undefined;
    switch (v) {
        .count => |c| try s.write(c),
        else => try s.write(rpc.limits.format(v, &buf)),
    }
}

/// One terminal's agent state. `since_ms` is left out where the caller has
/// no clock reading to give.
fn writeAgent(s: *std.json.Stringify, view: AgentView) std.Io.Writer.Error!void {
    const a = view.agent;
    try s.beginObject();
    try s.objectField("hooks");
    try s.write(@tagName(a.hooks));
    try s.objectField("state");
    try s.write(@tagName(a.state));
    if (view.since_ms) |ms| {
        try s.objectField("since_ms");
        try s.write(ms);
    }
    if (view.state_at_ms) |ms| {
        try s.objectField("state_at_ms");
        try s.write(ms);
    }
    if (view.event_at_ms) |ms| {
        try s.objectField("event_at_ms");
        try s.write(ms);
    }
    // Absent when nothing said them, on `quiet_ms`'s terms.
    inline for (.{ "session_id", "cli", "launcher", "detail", "note" }) |name| {
        if (@field(a, name).get()) |v| {
            try s.objectField(name);
            try s.write(v);
        }
    }
    // A note that stops short says so (task 1651): the start of a command
    // reads as all of it otherwise. terminal_turn's `pending_tool` has
    // the rest of an approval.
    if (a.note.get()) |v| if (a.note_bytes > v.len) {
        try s.objectField("note_truncated");
        try s.write(true);
        try s.objectField("note_bytes");
        try s.write(a.note_bytes);
    };
    try s.objectField("waiting_on_background");
    try s.write(a.waiting_on_background);
    // Absent when the agent does not report its tools, on `quiet_ms`'s
    // terms: zero is "nothing running", which is an answer (task 1625).
    if (a.tools) |n| {
        try s.objectField("tools_running");
        try s.write(n);
        if (a.tool.get()) |name| {
            try s.objectField("tool");
            try s.write(name);
        }
        if (view.tool_for_ms) |ms| {
            try s.objectField("tool_for_ms");
            try s.write(ms);
        }
    }
    try writeContext(s, a.context, view.context_age_ms);
    try s.endObject();
}

/// How full the context window is (`Bus.Context`, task 1779). Absent when
/// nothing has said, on `quiet_ms`'s terms; when the CLI said it has no
/// number, `used_percent` is `null` and `said` says so, so that it cannot
/// be read as 0.
fn writeContext(s: *std.json.Stringify, c: Bus.Context, age_ms: ?u64) std.Io.Writer.Error!void {
    if (c == .not_reported) return;
    try s.objectField("context");
    try s.beginObject();
    try s.objectField("said");
    try s.write(switch (c) {
        .not_reported => unreachable,
        .no_number => "no_number_yet",
        .used => "used",
    });
    try s.objectField("used_percent");
    switch (c) {
        .used => |u| try s.write(u.percent),
        .not_reported, .no_number => try s.write(null),
    }
    if (age_ms) |ms| {
        try s.objectField("age_ms");
        try s.write(ms);
    }
    try s.endObject();
}

// -- tests ------------------------------------------------------------------

const testing = std.testing;

fn parse(bytes: []const u8) ParseError!Parsed {
    return parseRequest(testing.allocator, bytes);
}

fn writeGroups(s: *std.json.Stringify, list: []const rpc.ChatGroupInfo) !void {
    try s.objectField("ok");
    try s.write(true);
    try s.objectField("groups");
    try s.beginArray();
    for (list) |g| {
        try s.beginObject();
        try s.objectField("name");
        try s.write(g.name);

        // Only written when there is one, so a member's listing
        // does not carry an empty field that invites the question
        // of what it would have said.
        if (g.brief.len > 0) {
            try s.objectField("brief");
            try s.write(g.brief);
        }

        // Next to the preview it explains, in the words `group_post`
        // uses for its own cut: what was written and what is here.
        if (g.brief_given) |given| {
            try s.objectField("brief_cut");
            try s.beginObject();
            try s.objectField("given");
            try s.write(given);
            try s.objectField("kept");
            try s.write(g.brief.len);
            try s.endObject();
        }

        // The same rule, pointed the other way: written only when
        // it is false, because a listing where every entry says
        // `joined: true` is a field that has never told anybody
        // anything. False means the group is there and the caller
        // is not in it -- which is what a restart leaves.
        if (!g.joined) {
            try s.objectField("joined");
            try s.write(false);
        }
        try s.endObject();
    }
    try s.endArray();
}

test "web_debug wire canonicalizes integer arguments" {
    var p = try parse(
        \\{"method":"web_debug","params":{"action":"setBreakpoint","args":{"scriptId":"a","lineNumber":1e0,"columnNumber":4294967295.0}}}
    );
    defer p.deinit();
    const args = p.value.web_debug.args;
    try testing.expectEqual(@as(i64, 1), args.get("lineNumber").?.integer);
    try testing.expectEqual(@as(i64, 4294967295), args.get("columnNumber").?.integer);
    try testing.expectError(error.BadParams, parse(
        \\{"method":"web_debug","params":{"action":"setBreakpoint","args":{"scriptId":"a","lineNumber":1.25}}}
    ));
    try testing.expectError(error.BadParams, parse(
        \\{"method":"web_debug","params":{"action":"scripts","args":{"cursor":4294967296}}}
    ));
}

test "a request with no params parses" {
    var p = try parse(
        \\{"method":"terminal_list"}
    );
    defer p.deinit();
    try testing.expect(p.value == .terminal_list);
}

test "an id may be a number" {
    var p = try parse(
        \\{"method":"clock_in","params":{"id":8738}}
    );
    defer p.deinit();
    try testing.expectEqual(@as(Bus.Id, 8738), p.value.clock_in.id);
}

test "an id may be the 0x string the host exports" {
    // This is what an agent reads out of GHOSTTY_SURFACE_ID, so it has to
    // work without the agent converting anything first.
    var p = try parse(
        \\{"method":"clock_in","params":{"id":"0x0000000000002222"}}
    );
    defer p.deinit();
    try testing.expectEqual(@as(Bus.Id, 0x2222), p.value.clock_in.id);
}

test "a negative id is refused rather than wrapped" {
    try testing.expectError(error.BadParams, parse(
        \\{"method":"clock_in","params":{"id":-1}}
    ));
}

test "terminal_send needs text" {
    try testing.expectError(error.BadParams, parse(
        \\{"method":"terminal_send","params":{"id":1}}
    ));

    var p = try parse(
        \\{"method":"terminal_send","params":{"id":1,"text":"继续"}}
    );
    defer p.deinit();
    try testing.expectEqualStrings("继续", p.value.terminal_send.text);
    try testing.expect(p.value.terminal_send.submit);
}

test "submit defaults to true and can be turned off" {
    var p = try parse(
        \\{"method":"terminal_send","params":{"id":1,"text":"x","submit":false}}
    );
    defer p.deinit();
    try testing.expect(!p.value.terminal_send.submit);
}

test "optional fields fall back to their defaults" {
    var p = try parse(
        \\{"method":"terminal_read","params":{"id":1}}
    );
    defer p.deinit();
    try testing.expectEqual(@as(u16, 0), p.value.terminal_read.lines);

    var q = try parse(
        \\{"method":"terminal_read","params":{"id":1,"lines":80}}
    );
    defer q.deinit();
    try testing.expectEqual(@as(u16, 80), q.value.terminal_read.lines);
}

test "terminal_highlight: seconds defaults to 30, and one too big to fit stays too big" {
    var p = try parse(
        \\{"method":"terminal_highlight","params":{"id":1}}
    );
    defer p.deinit();
    try testing.expectEqual(@as(u32, 30), p.value.terminal_highlight.seconds);
    try testing.expect(p.value.terminal_highlight.label == null);

    var q = try parse(
        \\{"method":"terminal_highlight","params":{"id":1,"seconds":0,"label":"#1635"}}
    );
    defer q.deinit();
    try testing.expectEqual(@as(u32, 0), q.value.terminal_highlight.seconds);
    try testing.expectEqualStrings("#1635", q.value.terminal_highlight.label.?);

    // Wrapped to 32 bits this would be 30, which is allowed.
    var r = try parse(
        \\{"method":"terminal_highlight","params":{"id":1,"seconds":4294967326}}
    );
    defer r.deinit();
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), r.value.terminal_highlight.seconds);
}

test "a lines count that cannot fit is refused" {
    try testing.expectError(error.BadParams, parse(
        \\{"method":"terminal_read","params":{"id":1,"lines":70000}}
    ));
}

test "unknown and missing methods are refused" {
    try testing.expectError(error.UnknownMethod, parse(
        \\{"method":"rm_rf"}
    ));
    try testing.expectError(error.UnknownMethod, parse(
        \\{"params":{}}
    ));
}

test "become_supervisor takes no parameters at all" {
    // It names the caller, and the caller is not something a request gets
    // to choose. A version of this that took an id would be a terminal
    // promoting *another* terminal, which is a different and much larger
    // power than the one being added.
    var p = try parse(
        \\{"method":"become_supervisor"}
    );
    defer p.deinit();
    try testing.expectEqual(rpc.Method.become_supervisor, p.value);

    // Params that came along anyway are refused. The comment here used to
    // say they were ignored because "the shape is no parameters, not an
    // empty object required" -- true of the shape, and the wrong thing to
    // do with it. `become_supervisor` acts on the caller; a request naming
    // an `id` has misunderstood it badly enough that carrying on and
    // promoting the caller instead would be answering a question nobody
    // asked.
    try testing.expectError(error.BadParams, parseRequest(testing.allocator,
        \\{"method":"become_supervisor","params":{"id":"0x2222"}}
    ));

    // An empty object is still no parameters.
    var empty = try parse(
        \\{"method":"become_supervisor","params":{}}
    );
    defer empty.deinit();
    try testing.expectEqual(rpc.Method.become_supervisor, empty.value);
}

test "the work mode methods are gone from the wire" {
    // Removed rather than left parsing and failing later: a method name
    // this build no longer honours should be unknown at the door, so an
    // agent asking gets told the name is wrong instead of a puzzling
    // refusal from somewhere deeper in.
    try testing.expectError(error.UnknownMethod, parse(
        \\{"method":"set_work_mode","params":{"id":1,"mode":"infinite_directed"}}
    ));
    try testing.expectError(error.UnknownMethod, parse(
        \\{"method":"get_work_mode","params":{"id":1}}
    ));
}

test "a parameter the method does not know is refused, not ignored" {
    // The bug this exists for: `set_watch` was asked to release a terminal
    // with the key spelled `watching`. The key was dropped, `watch` fell to
    // a default of true, and the reply said ok while the terminal had been
    // taken hold of instead -- the opposite of what was asked, reported as
    // success.
    try testing.expectError(error.BadParams, parseRequest(testing.allocator,
        \\{"method":"set_watch","params":{"id":1,"watching":false}}
    ));

    // The same misspelling on any other method, so this is not one guard
    // bolted onto one bug.
    try testing.expectError(error.BadParams, parseRequest(testing.allocator,
        \\{"method":"terminal_send","params":{"id":1,"text":"hi","subimt":false}}
    ));

    // A method that takes nothing at all takes nothing at all.
    try testing.expectError(error.BadParams, parseRequest(testing.allocator,
        \\{"method":"notices","params":{"id":1}}
    ));

    // And the correct spellings still parse, so the guard is not simply
    // refusing everything.
    var ok = try parseRequest(testing.allocator,
        \\{"method":"set_watch","params":{"id":1,"watch":false}}
    );
    defer ok.deinit();
    try testing.expect(!ok.value.set_watch.watch);
}

test "set_watch will not guess which direction was meant" {
    // It used to default to watching. Both directions are now spelled out,
    // because they are not equally easy to undo: letting go of a terminal
    // that should have been held costs a missed report, taking hold of one
    // that should have been released attaches a supervisor to somebody
    // else's work.
    try testing.expectError(error.BadParams, parseRequest(testing.allocator,
        \\{"method":"set_watch","params":{"id":1}}
    ));

    try testing.expectError(error.BadParams, parseRequest(testing.allocator,
        \\{"method":"set_watch","params":{"id":1,"watch":"yes"}}
    ));
}

test "a wrongly typed optional field is refused, not ignored" {
    // Silently dropping a field the caller clearly meant to set would hide
    // the mistake from an agent that has no other way to notice it.
    try testing.expectError(error.BadParams, parse(
        \\{"method":"clock_out","params":{"id":1,"reason":42}}
    ));

    var p = try parse(
        \\{"method":"clock_out","params":{"id":1,"reason":"nothing left to do"}}
    );
    defer p.deinit();
    try testing.expectEqualStrings("nothing left to do", p.value.clock_out.reason);
}

test "malformed input is refused rather than guessed at" {
    try testing.expectError(error.Malformed, parse("not json"));
    try testing.expectError(error.Malformed, parse("[1,2,3]"));
    try testing.expectError(error.Malformed, parse(""));
}

test "an unknown parameter is refused, and the envelope's own keys are not parameters" {
    // This test used to be called "unknown extra fields are ignored" and
    // asserted the opposite. It was not describing an oversight -- it was
    // holding the behaviour in place, which is how `set_watch` came to
    // take hold of a terminal when it was asked to let one go: the key was
    // spelled `watching`, it was dropped on the floor, and `watch` fell to
    // a default. A test can pin a defect as firmly as it can catch one.
    try testing.expectError(error.BadParams, parseRequest(testing.allocator,
        \\{"method":"me","params":{"unexpected":1}}
    ));

    // `id` and `jsonrpc` sit beside `params`, not inside it, and are the
    // transport's business rather than the method's.
    var p = try parse(
        \\{"method":"me","id":99,"jsonrpc":"2.0"}
    );
    defer p.deinit();
    try testing.expect(p.value == .me);
}

test "a response carries ids as the same text the host exports" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try writeResponse(&w, .{ .me = .{
        .id = 0x2222,
        .shown = true,
        .agent = .none,
        .agent_present = false,
        .startup_question = false,
        .left = null,
        .resources = null,
        .role = .watched,
        .duty = .on,
        .held = false,
        .quiet_ms = 1234,
        .watching = true,
        .rounds = 3,
    } });

    const out = w.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "\"0x0000000000002222\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"duty\":\"on\"") != null);
    try testing.expect(out[out.len - 1] == '\n');
}

test "a failure says what went wrong" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try writeResponse(&w, .{ .failed = .{
        .code = "TerminalHeld",
        .message = rpc.errorMessage(error.TerminalHeld),
    } });

    const out = w.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "\"ok\":false") != null);
    try testing.expect(std.mem.indexOf(u8, out, "holding this terminal") != null);
}

test "a response is one line" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const list = [_]TerminalInfo{
        .{ .id = 1, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null, .role = .supervisor, .duty = .on, .held = false, .quiet_ms = 0, .watching = false, .rounds = 0 },
        .{ .id = 2, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null, .role = .watched, .duty = .off, .held = true, .quiet_ms = 90_000, .watching = true, .rounds = 2 },
    };
    try writeResponse(&w, .{ .terminals = &list });

    const out = w.buffered();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\n"));
}

test "a listing says which terminals are out of reach, and which are not" {
    // Both halves. Always present, never omitted the way `quiet_ms` is:
    // absent there means "not measured", but there is no not-measured for
    // a shield, and a reader that had to infer `false` from a missing key
    // would read every older host as unshielded -- which is the wrong way
    // for this one to fail.
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const list = [_]TerminalInfo{
        .{ .id = 0x11, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null, .shielded = true },
        .{ .id = 0x22, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null, .role = .watched, .watching = true },
    };
    try writeResponse(&w, .{ .terminals = &list });

    const out = w.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "\"shielded\":true") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"shielded\":false") != null);

    // And it is said about a terminal nobody watches, which is the one it
    // is most often put on.
    const first = std.mem.indexOf(u8, out, "\"0x0000000000000011\"").?;
    const second = std.mem.indexOf(u8, out, "\"0x0000000000000022\"").?;
    const shield = std.mem.indexOf(u8, out, "\"shielded\":true").?;
    try testing.expect(shield > first and shield < second);
}

test "a listing says each terminal's colour and whether workers are kept out of it (#1699)" {
    // Both always present, as the shield is: a reader inferring `none` or
    // `allowed` from a missing key could not tell an older host from a
    // pane with nothing on it.
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const list = [_]TerminalInfo{
        .{ .id = 0x11, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null, .color = .orange, .workers = .refused },
        .{ .id = 0x22, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null },
    };
    try writeResponse(&w, .{ .terminals = &list });

    const out = w.buffered();
    const first = std.mem.indexOf(u8, out, "\"0x0000000000000011\"").?;
    const second = std.mem.indexOf(u8, out, "\"0x0000000000000022\"").?;
    const orange = std.mem.indexOf(u8, out, "\"color\":\"orange\"").?;
    const refused = std.mem.indexOf(u8, out, "\"workers\":\"refused\"").?;
    try testing.expect(orange > first and orange < second);
    try testing.expect(refused > first and refused < second);
    const none = std.mem.indexOf(u8, out, "\"color\":\"none\"").?;
    const allowed = std.mem.indexOf(u8, out, "\"workers\":\"allowed\"").?;
    try testing.expect(none > second);
    try testing.expect(allowed > second);
}

test "screen text goes out escaped, not raw" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // Terminal contents contain anything at all, including quotes, newlines
    // and control bytes. If any of that reached the wire unescaped it would
    // break framing, and a line-framed protocol would resynchronise in the
    // middle of someone's screen.
    try writeResponse(&w, .{ .text = "a\"b\nc\x1b[0m" });

    const out = w.buffered();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\n"));
    try testing.expect(std.mem.indexOf(u8, out, "\\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\\\"") != null);
}

test "an unwatched terminal is placed, but not measured" {
    // The two halves of the same rule: a terminal nobody is minding still
    // reports where it is and what its tab says, because those are what
    // put it back -- and reports no quiet time at all, because nothing is
    // sampling it. `"quiet_ms":0` would read as "busy this instant".
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const list = [_]TerminalInfo{
        .{
            .id = 0x11,
            .shown = true,
            .agent = .none,
            .agent_present = false,
            .startup_question = false,
            .left = null,
            .resources = null,
            .cwd = "/work/alpha",
            .title = "◑ colstat",
        },
        .{
            .id = 0x22,
            .shown = true,
            .agent = .none,
            .agent_present = false,
            .startup_question = false,
            .left = null,
            .resources = null,
            .role = .watched,
            .watching = true,
            .cwd = "/work/beta",
            .title = "◐ dedupe",
            .quiet_ms = 90_000,
            .rounds = 2,
        },
    };
    try writeResponse(&w, .{ .terminals = &list });
    const out = w.buffered();

    try testing.expect(std.mem.indexOf(u8, out, "\"cwd\":\"/work/alpha\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"title\":\"◑ colstat\"") != null);

    // One of the two is measured; the other says nothing rather than zero.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"quiet_ms\""));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"rounds\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"quiet_ms\":90000") != null);
}

test "a terminal that has never called a tool sends no call_silent_ms, not zero" {
    // Zero would say "called a tool this instant"; absent says it never
    // has, which is the true answer for a plain shell.
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const list = [_]TerminalInfo{
        .{ .id = 0x11, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null },
        .{ .id = 0x22, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null, .call_silent_ms = 1_320_000 },
    };
    try writeResponse(&w, .{ .terminals = &list });
    const out = w.buffered();

    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"call_silent_ms\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"call_silent_ms\":1320000") != null);
}

test "grouping reaches the wire, not just the in-memory Response (task 650)" {
    // `rpc.zig`'s own tests (e.g. "a terminal nobody grouped is null, not a
    // group of its own") check `Response.terminals[n].window` directly and
    // never call `writeTerminal` -- so they could not have caught `window`
    // and `tab` being absent from every line ever sent to an agent, which is
    // what a real Windows build's `terminal_list` response was until this
    // test existed to fail on it.
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const list = [_]TerminalInfo{
        .{ .id = 0x11, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null, .window = 1, .tab = 3 },
        .{ .id = 0x22, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null }, // nobody grouped this one: absent, not zero
    };
    try writeResponse(&w, .{ .terminals = &list });
    const out = w.buffered();

    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"window\""));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"tab\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"window\":1") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"tab\":3") != null);
}

test "a tab's place and title reach the wire, and are left out when nobody said (task 1571)" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const list = [_]TerminalInfo{
        .{ .id = 0x11, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null, .window = 1, .tab = 3, .tab_index = 2, .tab_title = "build" },
        .{ .id = 0x22, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null, .window = 1, .tab = 4 },
    };
    try writeResponse(&w, .{ .terminals = &list });
    const out = w.buffered();

    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"tab_index\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"tab_index\":2") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"tab_title\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"tab_title\":\"build\"") != null);
}

test "3137: whether a terminal is on screen reaches the wire, false and all" {
    // The third link in the chain, and the one that used to be silently
    // missing (task 650): `describe` putting the bit in the struct and
    // `terminal_list` handing the struct on are two files, and neither is
    // enough -- a field can be right in memory and never reach the bytes an
    // agent reads. Both values are checked, so a writer that always said
    // `true` would fail here rather than pass on the half that agrees.
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const list = [_]TerminalInfo{
        .{ .id = 0x11, .shown = false, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null },
        .{ .id = 0x22, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null },
    };
    try writeResponse(&w, .{ .terminals = &list });
    const out = w.buffered();

    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "\"shown\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"shown\":false") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"shown\":true") != null);
}

test "group_history parses its cursor and its limit" {
    var p = try parse(
        \\{"method":"group_history","params":{"group":"build","before_seq":10432,"limit":50}}
    );
    defer p.deinit();
    try testing.expectEqualStrings("build", p.value.group_history.group);
    try testing.expectEqual(@as(u64, 10432), p.value.group_history.before_seq);
    try testing.expectEqual(@as(u64, 50), p.value.group_history.limit);
}

test "a history request may omit the cursor and the limit" {
    // Zero means "from the newest", and the ceiling on a batch is applied
    // where the batch is fetched, not here.
    var p = try parse(
        \\{"method":"group_history","params":{"group":"build"}}
    );
    defer p.deinit();
    try testing.expectEqual(@as(u64, 0), p.value.group_history.before_seq);
    try testing.expectEqual(@as(u64, 0), p.value.group_history.limit);
}

test "task_history parses its cursor and its limit, and may omit both" {
    var p = try parse(
        \\{"method":"task_history","params":{"group":"build","before_seq":42,"limit":20}}
    );
    defer p.deinit();
    try testing.expectEqualStrings("build", p.value.task_history.group);
    try testing.expectEqual(@as(u64, 42), p.value.task_history.before_seq);
    try testing.expectEqual(@as(u64, 20), p.value.task_history.limit);

    var bare = try parse(
        \\{"method":"task_history","params":{"group":"build"}}
    );
    defer bare.deinit();
    try testing.expectEqual(@as(u64, 0), bare.value.task_history.before_seq);
    try testing.expectEqual(@as(u64, 0), bare.value.task_history.limit);
}

test "1978: a reowned line in a panel history reply says where it came from and by which session" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const events = [_]rpc.TaskEvent{
        .{ .seq = 8, .at_ms = 1, .op = "reowned", .task = 93, .title = "t", .owner = 0x3333, .state = "open", .progress = "working", .reowned = .{ .from = 0x2222, .via = "claude-code 55a835df" } },
        .{ .seq = 9, .at_ms = 2, .op = "progressed", .task = 93, .title = "t", .owner = 0x3333, .state = "open", .progress = "done" },
    };
    try writeResponse(&w, .{ .task_events = .{ .events = &events, .more = false } });
    const out = w.buffered();
    const second = std.mem.indexOf(u8, out, "\"seq\":9").?;
    const from = std.mem.indexOf(u8, out, "\"from\":\"0x0000000000002222\"").?;
    try testing.expect(from < second);
    const via = std.mem.indexOf(u8, out, "\"via\":\"claude-code 55a835df\"").?;
    try testing.expect(via < second);
    // Only on the line that has it.
    try testing.expect(std.mem.indexOf(u8, out[second..], "\"from\"") == null);
}

test "a panel history reply carries the event, its cursor and its clock" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const events = [_]rpc.TaskEvent{.{
        .seq = 7,
        .at_ms = 1_700_000_000_000,
        .op = "assigned",
        .task = 93,
        .title = "get the core building",
        .owner = 0x2222,
        .state = "open",
        .progress = "working",
    }};
    try writeResponse(&w, .{ .task_events = .{ .events = &events, .more = true } });
    const out = w.buffered();

    try testing.expect(std.mem.indexOf(u8, out, "\"seq\":7") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"op\":\"assigned\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"task\":93") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"at_ms\":1700000000000") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"more\":true") != null);

    // The owner is written the way every other id in this protocol is, so
    // one reader parses them all.
    try testing.expect(std.mem.indexOf(u8, out, "\"owner\":\"0x0000000000002222\"") != null);
}

test "a history reply carries the log cursor beside the group seq" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const lines = [_]rpc.ChatLine{.{
        .seq = 0,
        .log_seq = 10431,
        .from = 0x2222,
        .author = "worker-core",
        .at_ms = 1756000000000,
        .summary = false,
        .channel = 7,
        .text = "signature is settled",
    }};
    try writeResponse(&w, .{ .messages = .{ .lines = &lines, .more = true } });

    const out = w.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "\"log_seq\":10431") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"seq\":0") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"channel\":7") != null);
}

test "terminal_open place: absent is auto, and tab is not a preference" {
    // **Absent means `auto`, which is the thing most likely to be got wrong
    // by a reader.** A caller that omits `place` used to get a tab, so the
    // silent reading of "no place given" changed -- and a supervisor that
    // needs its own tab now has to say so.
    {
        var p = try parse(
            \\{"method":"terminal_open","params":{"cwd":"/tmp"}}
        );
        defer p.deinit();
        try testing.expectEqual(rpc.Placement.auto, p.value.terminal_open.place);
    }

    {
        var p = try parse(
            \\{"method":"terminal_open","params":{"cwd":"/tmp","place":"tab"}}
        );
        defer p.deinit();
        try testing.expectEqual(rpc.Placement.tab, p.value.terminal_open.place);
    }

    {
        var p = try parse(
            \\{"method":"terminal_open","params":{"cwd":"/tmp","place":"here"}}
        );
        defer p.deinit();
        try testing.expectEqual(rpc.Placement.here, p.value.terminal_open.place);
    }

    // A word nobody publishes is `auto` rather than a failed open: the three
    // names are about intent, and a guess should still get a terminal.
    {
        var p = try parse(
            \\{"method":"terminal_open","params":{"cwd":"/tmp","place":"beside-me"}}
        );
        defer p.deinit();
        try testing.expectEqual(rpc.Placement.auto, p.value.terminal_open.place);
    }
}

test "a configure that only sets a parameter does not read as switching off" {
    {
        var p = try parse(
            \\{"method":"plugin_configure","params":{"key":"webhook","params":{"url":"env:U"}}}
        );
        defer p.deinit();

        // Null, not false. A request that says nothing about `enabled` must
        // not reach the guard as a request to switch the plugin off.
        try testing.expect(p.value.plugin_configure.enabled == null);
        try testing.expectEqualStrings("url", p.value.plugin_configure.params[0].name);
        try testing.expectEqualStrings("env:U", p.value.plugin_configure.params[0].value);
    }

    {
        var p = try parse(
            \\{"method":"plugin_configure","params":{"key":"webhook","enabled":false}}
        );
        defer p.deinit();
        try testing.expectEqual(false, p.value.plugin_configure.enabled.?);
    }

    {
        // A string where a bool was meant is a typo, and a typo switches
        // nothing either way.
        var p = try parse(
            \\{"method":"plugin_configure","params":{"key":"webhook","enabled":"true"}}
        );
        defer p.deinit();
        try testing.expect(p.value.plugin_configure.enabled == null);
    }

    // A number where a value was meant is refused rather than dropped: the
    // caller meant something by it, and skipping the field would have it
    // believe a value had been set.
    try testing.expectError(error.BadParams, parse(
        \\{"method":"plugin_configure","params":{"key":"webhook","params":{"n":1}}}
    ));
}

test "a plugin's note for a person is written only where one was set" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const report = @import("report.zig");
    const list = [_]rpc.PluginView{
        // What `plugin_list` hands an agent: the note, and no note_say.
        .{ .key = "codex", .name = "Codex CLI", .note = "codex is installed but switched off" },
        // What the settings window reads: the same note, and the same
        // reason as a template to say.
        .{
            .key = "opencode",
            .name = "opencode",
            .note = "opencode is dormant",
            .note_say = .{ .key = .dormant, .template = report.NoteSay.templateOf(.dormant), .args = &.{"3"} },
        },
    };
    try writeResponse(&w, .{ .plugins = &list });
    const out = w.buffered();
    try testing.expectEqual(@as(usize, 2), count(out, "\"note\""));
    try testing.expectEqual(@as(usize, 1), count(out, "\"note_say\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"note_say\":{\"key\":\"dormant\",\"template\":\"It failed to start {1} time(s)") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"args\":[\"3\"]}") != null);
}

test "a plugin this release did not ship is listed as stray, and only that one" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const list = [_]rpc.PluginView{
        .{ .key = "gemini", .name = "Gemini CLI", .stray = true, .note = "gemini is in the bundled plugins directory but is not part of this release" },
        .{ .key = "codex", .name = "Codex CLI" },
    };
    try writeResponse(&w, .{ .plugins = &list });
    const out = w.buffered();
    // Written once, for the stray, and never as `false`: absent is "not one".
    try testing.expectEqual(@as(usize, 1), count(out, "\"stray\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"key\":\"gemini\",\"name\":\"Gemini CLI\",\"enabled\":false,\"stray\":true") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"stray\":false") == null);
}

test "a plugin listing round-trips" {
    // A few kilobytes, so on the heap: a listing carries every manifest's
    // declarations and is the one reply with no size cap of its own.
    const buf = try testing.allocator.alloc(u8, 16 * 1024);
    defer testing.allocator.free(buf);
    var w: std.Io.Writer = .fixed(buf);

    const archive_params = [_]rpc.PluginParamView{
        .{
            .name = "backend",
            .title = "Where to write",
            .required = true,
            .choices = &.{ "postgres", "file" },
            .holds = "literal",
            .shown = "postgres",
        },
        .{
            .name = "dsn",
            .title = "Postgres connection URI",
            .secret = true,
            .holds = "env:",
            .shown = "env:POLTER_PG",
        },
    };
    const notify_params = [_]rpc.PluginParamView{.{
        .name = "leftover",
        .holds = "literal",
        .undeclared = true,
    }};

    const list = [_]rpc.PluginView{
        .{
            .key = "chat-archive",
            .name = "Chat archive",
            .events = &.{"chat"},
            .calls = &.{"terminal_read"},
            .enabled = true,
            .groups = &.{"*"},
            .network = true,
            .exec = &.{"psql"},
            .params = &archive_params,
            .state = "feeding",
            .cursor = 1049,
            .failures = 0,
            .restart_pending = true,
            .note = "nothing is wrong",
        },
        .{
            .key = "webhook",
            .name = "Webhook",
            .events = &.{"terminal.quiet"},
            .params = &notify_params,
        },
    };

    try writeResponse(&w, .{ .plugins = &list });
    const out = w.buffered();

    try testing.expectEqual(@as(usize, 1), count(out, "\n"));
    try testing.expect(out[out.len - 1] == '\n');

    // The running one only. An absent cursor is what stops `0` being read
    // as "it has archived nothing".
    try testing.expectEqual(@as(usize, 1), count(out, "\"state\""));
    try testing.expectEqual(@as(usize, 1), count(out, "\"cursor\""));
    try testing.expectEqual(@as(usize, 1), count(out, "\"failures\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"cursor\":1049") != null);
    try testing.expectEqual(@as(usize, 1), count(out, "\"note\""));

    // With the running group, because only a running copy can be waiting
    // for a restart; both settings windows read their ↻ from here (#1697).
    try testing.expectEqual(@as(usize, 1), count(out, "\"restart_pending\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"failures\":0,\"restart_pending\":true") != null);

    // `holds` for every parameter, since it is what says a value is there
    // at all.
    try testing.expectEqual(@as(usize, 3), count(out, "\"holds\""));

    // `shown` for the two it is safe to show, and not for the undeclared
    // literal.
    try testing.expectEqual(@as(usize, 2), count(out, "\"shown\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"shown\":\"env:POLTER_PG\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"shown\":\"postgres\"") != null);

    try testing.expectEqual(@as(usize, 1), count(out, "\"undeclared\":true"));

    // What the manifest asked for, handed over unread so an agent can say
    // what it is about to switch on.
    // **`events` is where `kind` went**, and it is a list because a plugin
    // may subscribe to more than one -- which under `kind` took two plugins
    // to express. A reader asking "is this a notification channel" looks for
    // `terminal.quiet` in here.
    try testing.expect(std.mem.indexOf(
        u8,
        out,
        "\"wants\":{\"events\":[\"chat\"],\"calls\":[\"terminal_read\"]," ++
            "\"groups\":[\"*\"],\"network\":true,\"exec\":[\"psql\"]}",
    ) != null);
    try testing.expect(std.mem.indexOf(
        u8,
        out,
        "\"wants\":{\"events\":[\"terminal.quiet\"],\"calls\":[]," ++
            "\"groups\":[],\"network\":false,\"exec\":[]}",
    ) != null);

    // And there is no `kind` anywhere in the reply. The macOS settings list
    // read that field twice and missed a value both times; there is nothing
    // left to miss a value of.
    try testing.expect(std.mem.indexOf(u8, out, "\"kind\"") == null);
}

fn count(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |at| : (i = at + needle.len) n += 1;
    return n;
}

test "role_put carries the role as the object that was sent, and nothing else" {
    var p = try parse(
        \\{"method":"role_put","params":{"role":{"key":"archer","name":"射手","clis":{"claude-code":{"skills":{"default":false,"except":["skill:pdf"]}}}}}}
    );
    defer p.deinit();
    // Written back out, then read by the same parser as the file.
    const persona = @import("persona.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const role = try persona.parsePersonaLeaky(arena.allocator(), p.value.role_put.role);
    try testing.expectEqualStrings("射手", role.name);
    try testing.expectEqualStrings("skill:pdf", role.cli_skills.except[0]);

    // A role that is a string of JSON rather than an object is not a role:
    // accepting it would be a second format that nobody writes correctly.
    try testing.expectError(error.BadParams, parse(
        \\{"method":"role_put","params":{"role":"{\"key\":\"a\"}"}}
    ));
    try testing.expectError(error.BadParams, parse(
        \\{"method":"role_put","params":{}}
    ));
}

test "a JSON answer is carried under result as it was built" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeResponse(&out.writer, .{ .json = "{\"a\":[1,2]}" });
    // One line per answer: the newline is the frame.
    try testing.expectEqualStrings("{\"ok\":true,\"result\":{\"a\":[1,2]}}\n", out.written());
}

test "an answer is one line, whatever was put in it" {
    const alloc = testing.allocator;
    // Indented the way both hosts write a sidecar, with both line endings,
    // and with an escaped line break inside a string that must stay one.
    const indented = "{\n  \"version\": 2,\r\n  \"size\": [\n    299,\n    337\n  ],\n  \"note\": \"a\\nb\"\n}\n";

    const answers = [_]Response{
        .{ .json = indented },
        // Not JSON at all: a raw line break inside a string.
        .{ .json = "{\"a\":\"x\ny\"}" },
        .{ .json = "\n\r\n" },
        .{ .text = "one\ntwo\r\nthree" },
        .{ .failed = .{ .code = "No\nCode", .message = "one\ntwo\r\nthree" } },
    };
    for (answers) |answer| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeResponse(&out.writer, answer);
        const line = out.written();
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
        try testing.expectEqual(@as(usize, 0), std.mem.count(u8, line, "\r"));
        try testing.expectEqual(@as(u8, '\n'), line[line.len - 1]);
    }

    // And what arrives is what was sent, not just something on one line.
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeResponse(&out.writer, .{ .json = indented });
    try testing.expectEqualStrings(
        "{\"ok\":true,\"result\":{  \"version\": 2,  \"size\": [    299,    337  ],  \"note\": \"a\\nb\"}}\n",
        out.written(),
    );
}

test "task_assign: fresh is off unless asked for (#64)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const plain = try parseRequestLeaky(arena.allocator(),
        \\{"method":"task_assign","params":{"task":3,"id":"0x2222"}}
    );
    try testing.expect(!plain.task_assign.fresh);
    const fresh = try parseRequestLeaky(arena.allocator(),
        \\{"method":"task_assign","params":{"task":3,"id":"0x2222","fresh":true}}
    );
    try testing.expect(fresh.task_assign.fresh);
}

test "group_post: mention is ids in either form, and the reply has one row per name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const req = try parseRequestLeaky(arena.allocator(),
        \\{"method":"group_post","params":{"group":"build","text":"hi","mention":["0x2222",13107]}}
    );
    try testing.expectEqualSlices(Bus.Id, &.{ 0x2222, 0x3333 }, req.group_post.mention);

    // Absent is the plain post it always was.
    const plain = try parseRequestLeaky(arena.allocator(),
        \\{"method":"group_post","params":{"group":"build","text":"hi"}}
    );
    try testing.expectEqual(@as(usize, 0), plain.group_post.mention.len);

    // A malformed name refuses the request rather than being skipped.
    try testing.expectError(error.BadParams, parseRequestLeaky(arena.allocator(),
        \\{"method":"group_post","params":{"group":"build","text":"hi","mention":["bob"]}}
    ));

    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeResponse(&w, .{ .posted = .{
        .seq = 7,
        .cut = null,
        .deliveries = &.{
            .{ .id = 0x2222, .to = 0x2222 },
            .{ .id = 0x3333, .to = 0x1111, .rewritten = true, .code = "DraftInLine", .message = "m", .retry = .{ .attempts = 3, .every_ms = 15_000 } },
            .{ .id = 0, .to = null, .code = "NotATerminal", .message = "m" },
        },
    } });
    // `undelivered` counts every row with a code, retrying or not (#60).
    try testing.expectEqualStrings(
        \\{"ok":true,"seq":7,"cut":null,"undelivered":2,"deliveries":[{"id":"0x0000000000002222","to":"0x0000000000002222","rewritten":false,"delivered":true,"code":null,"message":null,"retry":null},{"id":"0x0000000000003333","to":"0x0000000000001111","rewritten":true,"delivered":false,"code":"DraftInLine","message":"m","retry":{"attempts":3,"every_ms":15000}},{"id":"0x0000000000000000","to":null,"rewritten":false,"delivered":false,"code":"NotATerminal","message":"m","retry":null}]}
    ++ "\n",
        w.buffered(),
    );
}

test "a worker pane passed over is named in the reply, with why (#1498)" {
    const alloc = testing.allocator;
    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeResponse(&out.writer, .{ .opened = .{
            .id = null,
            .watch = .unknown,
            .placed = .{ .tab = .no_pane_count },
            .passed_over = .{ .id = 0x2a, .why = .agent },
        } });
        const text = out.written();
        try testing.expect(std.mem.indexOf(u8, text, "\"passed_over\":{\"id\":\"0x") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"why\":\"agent\"}") != null);
    }
    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeResponse(&out.writer, .{ .opened = .{ .id = null, .watch = .unknown, .placed = .split, .passed_over = null } });
        try testing.expect(std.mem.indexOf(u8, out.written(), "passed_over") == null);
    }
}

test "every answer about a watch carries its reason onto the wire" {
    // This is the layer that could fold a reason back into a bare
    // `watching: false`, so it is held to each case here -- a consumer
    // cannot see a silence the producer made. The switch is exhaustive on
    // purpose: a new case does not compile until it is written down here.
    const alloc = testing.allocator;
    for (std.meta.tags(std.meta.Tag(OpenedWatch))) |tag| {
        const watch: OpenedWatch = switch (tag) {
            .not_asked => .not_asked,
            .watching => .watching,
            .later => .later,
            .unknown => .unknown,
            .refused => .{ .refused = "the reason, verbatim" },
        };
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeResponse(&out.writer, .{ .opened = .{ .id = null, .watch = watch, .placed = null, .passed_over = null } });
        const text = out.written();

        const named = try std.fmt.allocPrint(alloc, "\"watch\":\"{s}\"", .{@tagName(tag)});
        defer alloc.free(named);
        try testing.expect(std.mem.indexOf(u8, text, named) != null);

        switch (watch) {
            .not_asked => try testing.expect(std.mem.indexOf(u8, text, "\"watching\":false") != null),
            .watching => try testing.expect(std.mem.indexOf(u8, text, "\"watching\":true") != null),
            .later, .unknown => try testing.expect(std.mem.indexOf(u8, text, "\"watching\"") == null),
            .refused => |why| {
                try testing.expect(std.mem.indexOf(u8, text, "\"watching\":false") != null);
                try testing.expect(std.mem.indexOf(u8, text, why) != null);
            },
        }
    }
}

test "role_launch place: read exactly as terminal_open's" {
    for ([_]struct { json: []const u8, want: rpc.Placement }{
        .{ .json = "{\"method\":\"role_launch\",\"params\":{\"key\":\"hand\"}}", .want = .auto },
        .{ .json = "{\"method\":\"role_launch\",\"params\":{\"key\":\"hand\",\"place\":\"tab\"}}", .want = .tab },
        .{ .json = "{\"method\":\"role_launch\",\"params\":{\"key\":\"hand\",\"place\":\"here\"}}", .want = .here },
        .{ .json = "{\"method\":\"role_launch\",\"params\":{\"key\":\"hand\",\"place\":\"beside\"}}", .want = .auto },
        // Named and not built: read as itself, so that it is refused by
        // name instead of becoming `auto`.
        .{ .json = "{\"method\":\"role_launch\",\"params\":{\"key\":\"hand\",\"place\":\"stack\"}}", .want = .stack },
    }) |c| {
        var p = try parse(c.json);
        defer p.deinit();
        try testing.expectEqual(c.want, p.value.role_launch.place);
        // No terminal named: one is opened.
        try testing.expectEqual(@as(?Bus.Id, null), p.value.role_launch.in);
    }
}

test "role_launch in: a terminal that is already open is named by its id, and a bad one is refused" {
    for ([_]struct { json: []const u8, want: ?Bus.Id }{
        .{ .json = "{\"method\":\"role_launch\",\"params\":{\"key\":\"hand\",\"in\":\"0x2a\"}}", .want = 0x2a },
        .{ .json = "{\"method\":\"role_launch\",\"params\":{\"key\":\"hand\",\"in\":42}}", .want = 42 },
        .{ .json = "{\"method\":\"role_launch\",\"params\":{\"key\":\"hand\",\"in\":null}}", .want = null },
    }) |c| {
        var p = try parse(c.json);
        defer p.deinit();
        try testing.expectEqual(c.want, p.value.role_launch.in);
    }
    // Not "none": that would open a terminal nobody asked for.
    try testing.expectError(error.BadParams, parse("{\"method\":\"role_launch\",\"params\":{\"key\":\"hand\",\"in\":\"that one\"}}"));
    try testing.expectError(error.BadParams, parse("{\"method\":\"role_launch\",\"params\":{\"key\":\"hand\",\"in\":true}}"));
}

test "2573 C7: files_commit reads its choices, and one it does not know refuses the whole call" {
    var p = try parse("{\"method\":\"files_commit\",\"params\":{\"proposal_id\":\"x\",\"choices\":[\"use_mine\",\"use_theirs\",\"both\",{\"edit\":\"hi\"}],\"restore_gone\":true}}");
    defer p.deinit();
    const c = p.value.files_commit;
    try testing.expectEqual(@as(usize, 4), c.choices.len);
    try testing.expect(c.choices[0] == .use_mine);
    try testing.expect(c.choices[2] == .both);
    try testing.expectEqualStrings("hi", c.choices[3].edit);
    try testing.expect(c.restore_gone);
    for ([_][]const u8{
        "\"choices\":[\"use_mind\"]",
        "\"choices\":[{\"edit\":3}]",
        "\"choices\":[{}]",
        "\"choices\":[1]",
        "\"choices\":\"both\"",
    }) |bad| {
        const json = try std.fmt.allocPrint(testing.allocator, "{{\"method\":\"files_commit\",\"params\":{{\"proposal_id\":\"x\",{s}}}}}", .{bad});
        defer testing.allocator.free(json);
        try testing.expectError(error.BadParams, parse(json));
    }
    // Absent is none, and the scope of an open defaults to the file alone.
    var q = try parse("{\"method\":\"files_commit\",\"params\":{\"proposal_id\":\"x\"}}");
    defer q.deinit();
    try testing.expectEqual(@as(usize, 0), q.value.files_commit.choices.len);
    var o = try parse("{\"method\":\"files_open\",\"params\":{\"workdir_id\":\"w\",\"path\":\"a\"}}");
    defer o.deinit();
    try testing.expectEqual(rpc.files.Access.Scope.file, o.value.files_open.scope);
}

test "2149: a pid too big for u32 is refused, not cast" {
    // Review #5: `@intCast` here was a panic in Debug and ReleaseSafe, on a
    // request any terminal (and every plugin) can send. The reading is the
    // exit: a refused request, not a dead host.
    for ([_][]const u8{
        "{\"method\":\"resource_overview\",\"params\":{\"pid\":4294967296}}",
        "{\"method\":\"resource_overview\",\"params\":{\"pid\":-1}}",
        "{\"method\":\"resource_overview\",\"params\":{\"pid\":\"7\"}}",
        "{\"method\":\"resource_overview\",\"params\":{\"pid\":1.5}}",
    }) |json| {
        try testing.expectError(error.BadParams, parse(json));
    }
    // And the ones that do fit are read as themselves, so a guard that
    // refused everything would not pass this.
    for ([_]struct { json: []const u8, want: u32 }{
        .{ .json = "{\"method\":\"resource_overview\",\"params\":{\"pid\":7}}", .want = 7 },
        .{ .json = "{\"method\":\"resource_overview\",\"params\":{\"pid\":4294967295}}", .want = 4294967295 },
        .{ .json = "{\"method\":\"resource_overview\",\"params\":{}}", .want = 0 },
    }) |c| {
        var p = try parse(c.json);
        defer p.deinit();
        try testing.expectEqual(c.want, p.value.resource_overview.pid);
    }
}

test "wire: a screenshot call carries each parameter as the JSON it arrived as" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const req = try parseRequestLeaky(arena.allocator(),
        \\{"method":"screenshot_capture","params":{"target":"region","display":1,"rect":[1,2,30,40],
        \\ "annotations":[{"type":"text","at":[5,6],"text":"间距"}]}}
    );
    const args = req.screenshot_capture;
    try testing.expectEqualStrings("\"region\"", args.target);
    try testing.expectEqualStrings("1", args.display);
    try testing.expectEqualStrings("[1,2,30,40]", args.rect);
    try testing.expectEqualStrings("[{\"type\":\"text\",\"at\":[5,6],\"text\":\"间距\"}]", args.annotations);
    // Not given is empty, which is how "absent" is told from `null`.
    try testing.expectEqualStrings("", args.window_id);
    try testing.expectEqualStrings("", args.terminal);

    const bare = try parseRequestLeaky(arena.allocator(),
        \\{"method":"screenshot_windows"}
    );
    try testing.expect(bare == .screenshot_windows);

    const list = try parseRequestLeaky(arena.allocator(),
        \\{"method":"screenshot_list","params":{"limit":3}}
    );
    try testing.expectEqualStrings("3", list.screenshot_list.limit);

    // A parameter the tool does not have is a mistake, not something to drop.
    try testing.expectError(error.BadParams, parseRequestLeaky(arena.allocator(),
        \\{"method":"screenshot_capture","params":{"target":"display","window":5}}
    ));
    try testing.expectError(error.BadParams, parseRequestLeaky(arena.allocator(),
        \\{"method":"screenshot_windows","params":{"display":0}}
    ));
}

test "ControlRoom answer_prompt: the two moments are taken together or not at all" {
    var both = try parse(
        \\{"id":1,"method":"terminal_answer_prompt","params":{"id":"0x0000000000002222","state_at_ms":1000,"event_at_ms":3000}}
    );
    defer both.deinit();
    try testing.expectEqual(@as(?u64, 1000), both.value.terminal_answer_prompt.state_at_ms);
    try testing.expectEqual(@as(?u64, 3000), both.value.terminal_answer_prompt.event_at_ms);

    var neither = try parse(
        \\{"id":1,"method":"terminal_answer_prompt","params":{"id":"0x0000000000002222","choice":2}}
    );
    defer neither.deinit();
    try testing.expect(neither.value.terminal_answer_prompt.state_at_ms == null);
    try testing.expect(neither.value.terminal_answer_prompt.event_at_ms == null);
    try testing.expectEqual(@as(u8, 2), neither.value.terminal_answer_prompt.choice);

    try testing.expectError(error.BadParams, parse(
        \\{"id":1,"method":"terminal_answer_prompt","params":{"id":"0x0000000000002222","state_at_ms":1000}}
    ));
    try testing.expectError(error.BadParams, parse(
        \\{"id":1,"method":"terminal_answer_prompt","params":{"id":"0x0000000000002222","event_at_ms":1000}}
    ));
}

test "ControlRoom resume: me says the groups, the ones it is the supervisor of and the one it was started for -- a null when there is none" {
    var buf: [1024]u8 = undefined;

    // Started for a group: all three, named.
    var w: std.Io.Writer = .fixed(&buf);
    try writeResponse(&w, .{ .me = .{ .id = 1, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null, .membership = .{
        .groups = &.{ "web-app", "billing" },
        .supervisor_of = &.{"web-app"},
        .started_for = "web-app",
        .projects = &.{
            .{ .group = "web-app", .tie = .{ .bound = "web-app" }, .project = "web-app", .why = .none },
            .{ .group = "old", .tie = .undecided, .project = null, .why = .other_supervisor },
        },
    } } });
    try testing.expect(std.mem.indexOf(
        u8,
        w.buffered(),
        "\"groups\":[\"web-app\",\"billing\"],\"supervisor_of\":[\"web-app\"],\"started_for\":\"web-app\"",
    ) != null);
    // Which project each group it supervises has, and for one that has
    // none, a null and the reason.
    try testing.expect(std.mem.indexOf(
        u8,
        w.buffered(),
        "\"projects\":[{\"group\":\"web-app\",\"tie\":\"bound\",\"project\":\"web-app\",\"why\":\"none\"}," ++
            "{\"group\":\"old\",\"tie\":\"undecided\",\"project\":null,\"why\":\"other_supervisor\"}]",
    ) != null);

    // In nothing and started for nothing: said, as empty lists and a null.
    w = .fixed(&buf);
    try writeResponse(&w, .{ .me = .{ .id = 1, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null, .membership = .{
        .groups = &.{},
        .supervisor_of = &.{},
        .started_for = null,
        .projects = &.{},
    } } });
    try testing.expect(std.mem.indexOf(
        u8,
        w.buffered(),
        "\"groups\":[],\"supervisor_of\":[],\"started_for\":null,\"projects\":[]",
    ) != null);

    // Not `me`, or a host that could not say: none of the three keys.
    w = .fixed(&buf);
    try writeResponse(&w, .{ .me = .{ .id = 1, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null } });
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "started_for") == null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "supervisor_of") == null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"groups\"") == null);
}

test "Projects: group_project reads one of two words and guesses at no other" {
    var use = try parse(
        \\{"method":"group_project","params":{"group":"build","action":"use"}}
    );
    defer use.deinit();
    try testing.expectEqualStrings("build", use.value.group_project.group);
    try testing.expect(use.value.group_project.action == .use);

    var drop = try parse(
        \\{"method":"group_project","params":{"group":"build","action":"drop"}}
    );
    defer drop.deinit();
    try testing.expect(drop.value.group_project.action == .drop);

    for ([_][]const u8{
        \\{"method":"group_project","params":{"group":"build","action":"bind"}}
        ,
        \\{"method":"group_project","params":{"group":"build","action":""}}
        ,
        \\{"method":"group_project","params":{"group":"build"}}
        ,
        \\{"method":"group_project","params":{"action":"use"}}
        ,
    }) |bad| try testing.expectError(error.BadParams, parse(bad));
}

test "tidying: terminal_layout takes id, or into, and not both and not neither" {
    {
        var p = try parse(
            \\{"method":"terminal_layout","params":{"id":"0x2a","layout":{"pane":"0x2a"}}}
        );
        defer p.deinit();
        try testing.expectEqual(@as(Bus.Id, 0x2a), p.value.terminal_layout.id);
        try testing.expect(p.value.terminal_layout.into == .none);
    }
    {
        var p = try parse(
            \\{"method":"terminal_layout","params":{"into":{"new_tab_beside":"0x2a"},"layout":{"pane":"0x2b"}}}
        );
        defer p.deinit();
        try testing.expectEqual(@as(Bus.Id, 0), p.value.terminal_layout.id);
        try testing.expectEqual(@as(?Bus.Id, 0x2a), p.value.terminal_layout.into.terminal());
    }
    {
        var p = try parse(
            \\{"method":"terminal_layout","params":{"into":{"new_window":true},"layout":{"new":null}}}
        );
        defer p.deinit();
        try testing.expect(p.value.terminal_layout.into == .new_window);
    }
    // Neither: no tab to lay out and nowhere new to put one.
    try testing.expectError(error.BadParams, parse(
        \\{"method":"terminal_layout","params":{"layout":{"pane":"0x2a"}}}
    ));
    // Both: which one was meant is a guess.
    try testing.expectError(error.BadParams, parse(
        \\{"method":"terminal_layout","params":{"id":"0x2a","into":{"new_window":true},"layout":{"pane":"0x2a"}}}
    ));
    // A key spelled wrong is not "no into".
    try testing.expectError(error.BadParams, parse(
        \\{"method":"terminal_layout","params":{"into":{"new_tab":"0x2a"},"layout":{"pane":"0x2a"}}}
    ));
    try testing.expectError(error.BadParams, parse(
        \\{"method":"terminal_layout","params":{"into":{"new_window":false},"layout":{"pane":"0x2a"}}}
    ));
    try testing.expectError(error.BadParams, parse(
        \\{"method":"terminal_layout","params":{"into":{"new_window":true,"new_tab_beside":"0x2a"},"layout":{"pane":"0x2a"}}}
    ));
}

test "1797: terminal_stack is read, and needs both terminals" {
    {
        var p = try parse(
            \\{"method":"terminal_stack","params":{"id":"0x2a","onto":"0x2b"}}
        );
        defer p.deinit();
        try testing.expectEqual(@as(Bus.Id, 0x2a), p.value.terminal_stack.id);
        try testing.expectEqual(@as(Bus.Id, 0x2b), p.value.terminal_stack.onto);
    }
    try testing.expectError(error.BadParams, parse(
        \\{"method":"terminal_stack","params":{"id":"0x2a"}}
    ));
}

test "tidying: terminal_tab_move and role_launch's beside are read" {
    {
        var p = try parse(
            \\{"method":"terminal_tab_move","params":{"id":"0x2a","index":3,"window":"0x2b"}}
        );
        defer p.deinit();
        try testing.expectEqual(@as(Bus.Id, 0x2a), p.value.terminal_tab_move.id);
        try testing.expectEqual(@as(u32, 3), p.value.terminal_tab_move.index);
        try testing.expectEqual(@as(Bus.Id, 0x2b), p.value.terminal_tab_move.window);
    }
    {
        var p = try parse(
            \\{"method":"terminal_tab_move","params":{"id":"0x2a","index":0}}
        );
        defer p.deinit();
        try testing.expectEqual(@as(Bus.Id, 0), p.value.terminal_tab_move.window);
    }
    try testing.expectError(error.BadParams, parse(
        \\{"method":"terminal_tab_move","params":{"id":"0x2a"}}
    ));
    try testing.expectError(error.BadParams, parse(
        \\{"method":"terminal_tab_move","params":{"id":"0x2a","index":-1}}
    ));
    {
        var p = try parse(
            \\{"method":"role_launch","params":{"key":"hand","beside":"0x2a"}}
        );
        defer p.deinit();
        try testing.expectEqual(@as(?Bus.Id, 0x2a), p.value.role_launch.beside);
    }
}

test "1971: role_launch reads `group`, and an absent one is empty" {
    {
        var p = try parse(
            \\{"method":"role_launch","params":{"key":"hand","group":"shop-web"}}
        );
        defer p.deinit();
        try testing.expectEqualStrings("shop-web", p.value.role_launch.group);
    }
    {
        var p = try parse(
            \\{"method":"role_launch","params":{"key":"hand"}}
        );
        defer p.deinit();
        try testing.expectEqualStrings("", p.value.role_launch.group);
    }
}

test "1993: limits are read where they are given, refused by key, and terminal_limits needs them" {
    {
        var p = try parse(
            \\{"method":"role_launch","params":{"key":"hand","limits":{"memory":{"kill":"19G"}}}}
        );
        defer p.deinit();
        try testing.expect(p.value.role_launch.limits.given.hasKill());
    }
    {
        var p = try parse(
            \\{"method":"terminal_open","params":{"cwd":"/tmp","limits":{"memory":{"kill":19}}}}
        );
        defer p.deinit();
        try testing.expectEqualStrings("limits.memory.kill", p.value.terminal_open.limits.bad[0..18]);
    }
    {
        var p = try parse(
            \\{"method":"terminal_open","params":{"cwd":"/tmp"}}
        );
        defer p.deinit();
        try testing.expect(p.value.terminal_open.limits == .absent);
    }
    {
        var p = try parse(
            \\{"method":"terminal_limits","params":{"id":"0x22","limits":{}}}
        );
        defer p.deinit();
        try testing.expect(p.value.terminal_limits.limits.given.isEmpty());
    }
    try testing.expectError(error.BadParams, parse(
        \\{"method":"terminal_limits","params":{"id":"0x22"}}
    ));
}

test "#62: set_quiescence_threshold takes either threshold, and refuses neither" {
    {
        var p = try parse(
            \\{"method":"set_quiescence_threshold","params":{"id":"0x22","ms":60000}}
        );
        defer p.deinit();
        try testing.expectEqual(@as(?u64, 60_000), p.value.set_quiescence_threshold.ms);
        try testing.expect(p.value.set_quiescence_threshold.no_tool_call_ms == .keep);
    }
    {
        var p = try parse(
            \\{"method":"set_quiescence_threshold","params":{"id":"0x22","no_tool_call_ms":2700000}}
        );
        defer p.deinit();
        try testing.expect(p.value.set_quiescence_threshold.ms == null);
        try testing.expectEqual(@as(u64, 2_700_000), p.value.set_quiescence_threshold.no_tool_call_ms.ms);
    }
    {
        var p = try parse(
            \\{"method":"set_quiescence_threshold","params":{"id":"0x22","no_tool_call_ms":null}}
        );
        defer p.deinit();
        try testing.expect(p.value.set_quiescence_threshold.no_tool_call_ms == .configured);
    }
    try testing.expectError(error.BadParams, parse(
        \\{"method":"set_quiescence_threshold","params":{"id":"0x22"}}
    ));
    try testing.expectError(error.BadParams, parse(
        \\{"method":"set_quiescence_threshold","params":{"id":"0x22","no_tool_call_ms":-1}}
    ));
}

test "1746: a terminal says whether its CLI is asking the person a question before it starts, true or false" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const list = [_]TerminalInfo{
        .{ .id = 0x11, .shown = true, .agent = .none, .agent_present = false, .startup_question = true, .left = null, .resources = null },
        .{ .id = 0x22, .shown = true, .agent = .none, .agent_present = true, .startup_question = false, .left = null, .resources = null },
    };
    try writeResponse(&w, .{ .terminals = &list });
    const out = w.buffered();
    const asking = std.mem.count(u8, out, "\"startup_question\":true");
    try testing.expectEqual(@as(usize, 1), asking);
    const not_asking = std.mem.count(u8, out, "\"startup_question\":false");
    try testing.expectEqual(@as(usize, 1), not_asking);
}

test "#63: a terminal says whether an agent is connected from it, true or false" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const list = [_]TerminalInfo{
        .{ .id = 0x11, .shown = true, .agent = .none, .agent_present = true, .startup_question = false, .left = null, .resources = null },
        .{ .id = 0x22, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = null, .resources = null },
    };
    try writeResponse(&w, .{ .terminals = &list });
    const out = w.buffered();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"agent_present\":true"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"agent_present\":false"));
}

test "1802: a terminal says whether its agent has left, and why, null included" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const list = [_]TerminalInfo{
        .{ .id = 0x11, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = .unknown, .resources = null },
        .{ .id = 0x22, .shown = true, .agent = .none, .agent_present = false, .startup_question = false, .left = .failed, .resources = null },
        .{ .id = 0x33, .shown = true, .agent = .none, .agent_present = true, .startup_question = false, .left = null, .resources = null },
    };
    try writeResponse(&w, .{ .terminals = &list });
    const out = w.buffered();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"left\":\"unknown\""));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"left\":\"failed\""));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"left\":null"));
}

test "squad: task_list 的每一行都写 seats，座位的字段齐全；没有小队的任务写空数组" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const seats = [_]rpc.SeatView{
        .{ .alias = "dev", .role = "worker-dev", .slot = "filled", .id = 0x11, .session = "claude abcd1234", .lead = true, .held = true },
        .{ .alias = "test", .role = "worker-test", .slot = "empty", .id = 0, .session = "", .lead = false, .held = false },
    };
    const rows = [_]rpc.TaskView{
        .{ .id = 1, .title = "squad", .owner = 0x11, .state = "open", .progress = "working", .kind = "feature", .seats = &seats },
        .{ .id = 2, .title = "alone", .owner = 0, .state = "open", .progress = "queued", .kind = "bug", .seats = &.{} },
    };
    try writeResponse(&w, .{ .tasks = .{ .rows = &rows } });
    const out = w.buffered();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "\"seats\":"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\"seats\":[]"));
    try testing.expect(std.mem.indexOf(u8, out, "\"alias\":\"dev\",\"role\":\"worker-dev\",\"slot\":\"filled\",\"terminal\":\"0x0000000000000011\",\"session\":\"claude abcd1234\",\"lead\":true,\"held\":true") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"slot\":\"empty\",\"terminal\":\"0x0000000000000000\"") != null);
}

test "wire: task_list carries its limit -- a page, not the whole panel" {
    var p = try parse(
        \\{"method":"task_list","params":{"group":"build","limit":5}}
    );
    defer p.deinit();
    try testing.expectEqualStrings("build", p.value.task_list.group);
    try testing.expectEqual(@as(u64, 5), p.value.task_list.limit);
}

test "wire: task_list carries its before cursor" {
    var p = try parse(
        \\{"method":"task_list","params":{"group":"build","before":3200}}
    );
    defer p.deinit();
    try testing.expectEqual(@as(u64, 3200), p.value.task_list.before);
}

test "wire: task_list carries the state it was asked for" {
    var p = try parse(
        \\{"method":"task_list","params":{"group":"build","state":"closed"}}
    );
    defer p.deinit();
    try testing.expectEqualStrings("closed", p.value.task_list.state);

    // A word the panel does not have is not the wire's to judge: it is
    // carried through and refused by the host, which is the only side that
    // knows the names. Dropping it here would answer a narrower question
    // with the whole panel.
    var bad = try parse(
        \\{"method":"task_list","params":{"group":"build","state":"closd"}}
    );
    defer bad.deinit();
    try testing.expectEqualStrings("closd", bad.value.task_list.state);
}

test "wire: task_list carries its owner" {
    var p = try parse(
        \\{"method":"task_list","params":{"group":"build","owner":"0x0000000000002222"}}
    );
    defer p.deinit();
    try testing.expectEqual(@as(Bus.Id, 0x2222), p.value.task_list.owner);

    var num = try parse(
        \\{"method":"task_list","params":{"group":"build","owner":8738}}
    );
    defer num.deinit();
    try testing.expectEqual(@as(Bus.Id, 8738), num.value.task_list.owner);
}

test "wire: task_list carries its match substring" {
    var p = try parse(
        \\{"method":"task_list","params":{"group":"build","match":"3162"}}
    );
    defer p.deinit();
    try testing.expectEqualStrings("3162", p.value.task_list.match);
}

test "wire: task_list with no filters is what it always was" {
    var p = try parse(
        \\{"method":"task_list","params":{"group":"build"}}
    );
    defer p.deinit();
    const q = p.value.task_list;
    try testing.expectEqual(@as(u64, 0), q.limit);
    try testing.expectEqual(@as(u64, 0), q.before);
    try testing.expectEqualStrings("", q.state);
    try testing.expectEqual(@as(Bus.Id, 0), q.owner);
    try testing.expectEqualStrings("", q.match);
}

test "wire: a filter of the wrong shape is refused, not dropped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.BadParams, parseRequestLeaky(arena.allocator(),
        \\{"method":"task_list","params":{"group":"build","limit":"five"}}
    ));
    try testing.expectError(error.BadParams, parseRequestLeaky(arena.allocator(),
        \\{"method":"task_list","params":{"group":"build","state":5}}
    ));
    try testing.expectError(error.BadParams, parseRequestLeaky(arena.allocator(),
        \\{"method":"task_list","params":{"group":"build","before":-1}}
    ));
}

test "wire: a task_list answer always writes done_unclosed, zero included" {
    const rows = [_]rpc.TaskView{
        .{ .id = 1, .title = "open", .owner = 0, .state = "open", .progress = "open", .kind = "bug", .seats = &.{} },
    };

    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeResponse(&w, .{ .tasks = .{ .rows = &rows, .done_unclosed = 3 } });
    const out = w.buffered();
    // Written before the rows, and as a number rather than left out --
    // "none" and "the field was dropped" must not read the same.
    const done_at = std.mem.indexOf(u8, out, "\"done_unclosed\":3");
    const rows_at = std.mem.indexOf(u8, out, "\"tasks\":");
    try testing.expect(done_at != null and rows_at != null);
    try testing.expect(done_at.? < rows_at.?);

    var buf2: [2048]u8 = undefined;
    var w2: std.Io.Writer = .fixed(&buf2);
    try writeResponse(&w2, .{ .tasks = .{ .rows = &rows } });
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "\"done_unclosed\":0") != null);
}

test "3928: Web Debugger RPC accepts no asserted identity or consent" {
    for ([_][]const u8{ "web_status", "web_diagnose" }) |method| {
        const line = try std.fmt.allocPrint(testing.allocator, "{{\"method\":\"{s}\",\"params\":{{\"session\":\"spoofed\"}}}}", .{method});
        defer testing.allocator.free(line);
        try testing.expectError(error.BadParams, parse(line));
    }
    try testing.expectError(error.UnknownMethod, parse("{\"method\":\"web_host_redeem\"}"));
}
