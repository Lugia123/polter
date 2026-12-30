//! Application runtime for the embedded version of Ghostty. The embedded
//! version is when Ghostty is embedded within a parent host application,
//! rather than owning the application lifecycle itself. This is used for
//! example for the macOS build of Ghostty so that we can use a native
//! Swift+XCode-based application.

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const objc = @import("objc");
const apprt = @import("../apprt.zig");
const font = @import("../font/main.zig");
const global = @import("../global.zig");
const input = @import("../input.zig");
const internal_os = @import("../os/main.zig");
const renderer = @import("../renderer.zig");
const terminal = @import("../terminal/main.zig");
const CoreApp = @import("../App.zig");
const CoreInspector = @import("../inspector/main.zig").Inspector;
const CoreSurface = @import("../Surface.zig");
const poltergeistpkg = @import("../poltergeist/main.zig");
const configpkg = @import("../config.zig");
const Config = configpkg.Config;
const String = @import("../main_c.zig").String;
const lib = @import("../lib/main.zig");

const log = std.log.scoped(.embedded_window);

pub const resourcesDir = internal_os.resourcesDir;

pub const App = struct {
    /// Because we only expect the embedding API to be used in embedded
    /// environments, the options are extern so that we can expose it
    /// directly to a C callconv and not pay for any translation costs.
    ///
    /// C type: ghostty_runtime_config_s
    pub const Options = extern struct {
        /// These are just aliases to make the function signatures below
        /// more obvious what values will be sent.
        const AppUD = ?*anyopaque;
        const SurfaceUD = ?*anyopaque;

        /// Userdata that is passed to all the callbacks.
        userdata: AppUD = null,

        /// True if the selection clipboard is supported.
        supports_selection_clipboard: bool = false,

        /// Callback called to wakeup the event loop. This should trigger
        /// a full tick of the app loop.
        wakeup: *const fn (AppUD) callconv(.c) void,

        /// Callback called to handle an action.
        action: *const fn (*App, apprt.Target.C, apprt.Action.C) callconv(.c) bool,

        /// Read the clipboard value. The result only reports facts about
        /// the clipboard: whether the request was started (in which case
        /// complete_clipboard_request or deny_clipboard_request must
        /// eventually be called with the given state pointer), whether the
        /// clipboard has no servable contents, or whether the clipboard
        /// can't be read at all. How each non-started state is answered is
        /// up to the core.
        ///
        /// The MIME types are exactly the representations the caller wants
        /// served; the embedder should read only those. Text-like types
        /// are always requested as the canonical "text/plain". The final
        /// bool asks for the listing of all MIME types available on the
        /// clipboard to be delivered with the completion.
        read_clipboard: *const fn (
            SurfaceUD,
            c_int,
            *apprt.ClipboardRequest,
            [*]const [*:0]const u8,
            usize,
            bool,
        ) callconv(.c) apprt.ClipboardReadResult,

        /// This may be called after a read clipboard call to request
        /// confirmation that the clipboard value is safe to read. The
        /// embedder must call complete_clipboard_request (usually with
        /// the confirmation's contents, which are only borrowed for
        /// this call) or deny_clipboard_request with the given request.
        confirm_read_clipboard: *const fn (
            SurfaceUD,
            *const CTypes.ClipboardConfirm,
            *apprt.ClipboardRequest,
            apprt.ClipboardRequestType,
        ) callconv(.c) void,

        /// Write the clipboard value.
        write_clipboard: *const fn (
            SurfaceUD,
            c_int,
            [*]const CTypes.ClipboardContent,
            usize,
            bool,
        ) callconv(.c) void,

        /// Close the current surface given by this function.
        close_surface: ?*const fn (SurfaceUD, bool) callconv(.c) void = null,
    };

    /// This is the key event sent for ghostty_surface_key and
    /// ghostty_app_key.
    pub const KeyEvent = struct {
        action: input.Action,
        mods: input.Mods,
        consumed_mods: input.Mods,
        keycode: u32,
        text: ?[:0]const u8,
        unshifted_codepoint: u32,
        composing: bool,

        /// Convert a libghostty key event into a core key event.
        fn core(self: KeyEvent) ?input.KeyEvent {
            const text: []const u8 = if (self.text) |v| v else "";
            const unshifted_codepoint: u21 = std.math.cast(
                u21,
                self.unshifted_codepoint,
            ) orelse 0;

            // We want to get the physical unmapped key to process keybinds.
            const physical_key = keycode: for (input.keycodes.entries) |entry| {
                if (entry.native == self.keycode) break :keycode entry.key;
            } else .unidentified;

            // Build our final key event
            return .{
                .action = self.action,
                .key = physical_key,
                .mods = self.mods,
                .consumed_mods = self.consumed_mods,
                .composing = self.composing,
                .utf8 = text,
                .unshifted_codepoint = unshifted_codepoint,
            };
        }
    };

    core_app: *CoreApp,
    opts: Options,

    /// The keyboard layout keymap. This is lazily initialized on first
    /// use because creating it requires talking to the text input
    /// system (TIS on macOS), and the first such call in a process is
    /// slow (multiple milliseconds). It is only needed once keyboard
    /// events start flowing, at which point the system is warm.
    keymap: ?input.Keymap,

    /// The configuration for the app. This is owned by this structure.
    config: Config,

    /// Why the last `ghostty_surface_new` on this app returned null, for
    /// `ghostty_app_last_error` (#18). Empty until a surface fails; cleared
    /// when the next one starts. See `apprt/failure.zig`.
    last_error_buf: [512]u8 = undefined,
    last_error_len: usize = 0,

    pub fn init(
        self: *App,
        core_app: *CoreApp,
        config: *const Config,
        opts: Options,
    ) !void {
        // We have to clone the config.
        const alloc = core_app.alloc;
        var config_clone = try config.clone(alloc);
        errdefer config_clone.deinit();

        self.* = .{
            .core_app = core_app,
            .config = config_clone,
            .opts = opts,
            .keymap = null,
        };
    }

    pub fn terminate(self: *App) void {
        if (self.keymap) |*v| v.deinit();
        self.config.deinit();
    }

    /// Returns true if there are global keybinds the host has to watch the
    /// keyboard for. **Narrower than "any global keybind"** since
    /// `screenshot` got a global default: see
    /// `Binding.Set.hasGlobalNeedingEventTap` for which are left out and why.
    pub fn hasGlobalKeybinds(self: *const App) bool {
        return self.config.keybind.set.hasGlobalNeedingEventTap();
    }

    /// The target of a key event. This is used to determine some subtly
    /// different behavior between app and surface key events.
    pub const KeyTarget = union(enum) {
        app,
        surface: *Surface,
    };

    /// See CoreApp.focusEvent
    pub fn focusEvent(self: *App, focused: bool) void {
        self.core_app.focusEvent(focused);
    }

    /// See CoreApp.keyEvent.
    pub fn keyEvent(
        self: *App,
        target: KeyTarget,
        event: KeyEvent,
    ) !bool {
        // Convert our C key event into a Zig one.
        const input_event: input.KeyEvent = event.core() orelse
            return false;

        // Invoke the core Ghostty logic to handle this input.
        const effect: CoreSurface.InputEffect = switch (target) {
            .app => if (self.core_app.keyEvent(
                self,
                input_event,
            )) .consumed else .ignored,

            .surface => |surface| try surface.core_surface.keyCallback(
                input_event,
            ),
        };

        return switch (effect) {
            .closed => true,
            .ignored => false,
            .consumed => true,
        };
    }

    /// This should be called whenever the keyboard layout was changed.
    pub fn reloadKeymap(self: *App) !void {
        // Reload the keymap. If it was never initialized we don't need
        // to do anything since lazy initialization will pick up the
        // current layout.
        if (self.keymap) |*v| try v.reload();
    }

    /// Loads the keyboard layout.
    ///
    /// Kind of expensive so this should be avoided if possible. When I say
    /// "kind of expensive" I mean that its not something you probably want
    /// to run on every keypress.
    pub fn keyboardLayout(self: *App) input.KeyboardLayout {
        // We only support keyboard layout detection on macOS.
        if (comptime builtin.os.tag != .macos) return .unknown;

        // Lazily initialize the keymap.
        const keymap: *input.Keymap = keymap: {
            if (self.keymap == null) {
                self.keymap = input.Keymap.init() catch |err| {
                    log.warn("error initializing keymap err={}", .{err});
                    return .unknown;
                };
            }

            break :keymap &self.keymap.?;
        };

        // Any layout larger than this is not something we can handle.
        var buf: [256]u8 = undefined;
        const id = keymap.sourceId(&buf) catch |err| {
            comptime assert(@TypeOf(err) == error{OutOfMemory});
            return .unknown;
        };

        return input.KeyboardLayout.mapAppleId(id) orelse .unknown;
    }

    pub fn wakeup(self: *const App) void {
        self.opts.wakeup(self.opts.userdata);
    }

    pub fn wait(self: *const App) !void {
        _ = self;
    }

    /// Create a new surface for the app.
    fn newSurface(self: *App, opts: Surface.Options, managed: ?CoreApp.ManagedCliTab.Claim) !*Surface {
        // Grab a surface allocation because we're going to need it.
        var surface = try self.core_app.alloc.create(Surface);
        errdefer self.core_app.alloc.destroy(surface);

        // Create the surface
        try surface.initWithManagedCli(self, opts, managed);
        errdefer surface.deinit();

        return surface;
    }

    /// Close the given surface.
    pub fn closeSurface(self: *App, surface: *Surface) void {
        surface.deinit();
        self.core_app.alloc.destroy(surface);
    }

    pub fn redrawInspector(self: *App, surface: *Surface) void {
        _ = self;
        surface.queueInspectorRender();
    }

    /// Perform a given action. Returns `true` if the action was able to be
    /// performed, `false` otherwise.
    pub fn performAction(
        self: *App,
        target: apprt.Target,
        comptime action: apprt.Action.Key,
        value: apprt.Action.Value(action),
    ) !bool {
        // Special case certain actions before they are sent to the
        // embedded apprt.
        self.performPreAction(target, action, value);

        log.debug("dispatching action target={t} action={} value={any}", .{
            target,
            action,
            value,
        });
        return self.opts.action(
            self,
            target.cval(),
            @unionInit(apprt.Action, @tagName(action), value).cval(),
        );
    }

    fn performPreAction(
        self: *App,
        target: apprt.Target,
        comptime action: apprt.Action.Key,
        value: apprt.Action.Value(action),
    ) void {
        // Special case certain actions before they are sent to the embedder
        switch (action) {
            .set_title => switch (target) {
                .app => {},
                .surface => |surface| {
                    // Store it so `getTitle` can answer -- through
                    // `apprt.Title`, which keeps a name somebody chose
                    // (`explicit`) from being replaced by the next title the
                    // program reports. If we get an allocation error we just
                    // ignore it, since this only breaks a few minor things.
                    surface.rt_surface.title.set(
                        self.core_app.alloc,
                        value.title,
                        value.explicit,
                    ) catch {};
                },
            },

            .config_change => switch (target) {
                .surface => {},

                // For app updates, we update our core config. We need to
                // clone it because the caller owns the param.
                .app => if (value.config.clone(self.core_app.alloc)) |config| {
                    self.config.deinit();
                    self.config = config;
                } else |err| {
                    log.err("error updating app config err={}", .{err});
                },
            },

            else => {},
        }
    }

    /// Send the given IPC to a running Ghostty. Returns `true` if the action was
    /// able to be performed, `false` otherwise.
    ///
    /// Note that this is a static function. Since this is called from a CLI app (or
    /// some other process that is not Ghostty) there is no full-featured apprt App
    /// to use.
    pub fn performIpc(
        _: Allocator,
        _: apprt.ipc.Target,
        comptime action: apprt.ipc.Action.Key,
        _: apprt.ipc.Action.Value(action),
    ) (Allocator.Error || apprt.ipc.Errors)!bool {
        switch (action) {
            .new_window => return false,
            .new_tab => return false,
            .toggle_quick_terminal => return false,
        }
    }
};

/// Platform-specific configuration for libghostty.
pub const Platform = union(PlatformTag) {
    macos: MacOS,
    ios: IOS,
    win32: Win32,

    // If our build target for libghostty is not darwin then we do
    // not include macos support at all.
    pub const MacOS = if (builtin.target.os.tag.isDarwin()) struct {
        /// The view to render the surface on.
        nsview: objc.Object,
    } else void;

    pub const IOS = if (builtin.target.os.tag.isDarwin()) struct {
        /// The view to render the surface on.
        uiview: objc.Object,
    } else void;

    // If our build target for libghostty is not Windows then we do
    // not include win32 support at all.
    pub const Win32 = if (builtin.target.os.tag == .windows) struct {
        /// The window to render the surface on.
        hwnd: *anyopaque,
    } else void;

    // The C ABI compatible version of this union. The tag is expected
    // to be stored elsewhere.
    pub const C = extern union {
        macos: extern struct {
            nsview: ?*anyopaque,
        },

        ios: extern struct {
            uiview: ?*anyopaque,
        },

        win32: extern struct {
            hwnd: ?*anyopaque,
        },
    };

    /// Initialize a Platform a tag and configuration from the C ABI.
    pub fn init(tag_int: c_int, c_platform: C) !Platform {
        const tag = std.enums.fromInt(PlatformTag, tag_int) orelse return error.InvalidEnumTag;
        return switch (tag) {
            .macos => if (MacOS != void) macos: {
                const config = c_platform.macos;
                const nsview = objc.Object.fromId(config.nsview orelse
                    break :macos error.NSViewMustBeSet);
                break :macos .{ .macos = .{ .nsview = nsview } };
            } else error.UnsupportedPlatform,

            .ios => if (IOS != void) ios: {
                const config = c_platform.ios;
                const uiview = objc.Object.fromId(config.uiview orelse
                    break :ios error.UIViewMustBeSet);
                break :ios .{ .ios = .{ .uiview = uiview } };
            } else error.UnsupportedPlatform,

            .win32 => if (Win32 != void) win32: {
                const config = c_platform.win32;
                const hwnd = config.hwnd orelse
                    break :win32 error.HwndMustBeSet;
                break :win32 .{ .win32 = .{ .hwnd = hwnd } };
            } else error.UnsupportedPlatform,
        };
    }
};

pub const PlatformTag = enum(c_int) {
    // "0" is reserved for invalid so we can detect unset values
    // from the C API.

    // New platforms MUST be added to the end (with the next highest value)
    // since these values map directly to the C enum and are part of the ABI.

    macos = 1,
    ios = 2,
    win32 = 3,

    // This test runs because `src/apprt.zig`'s `test` block says
    // `_ = embedded.PlatformTag;`. Nothing else would pull it in: `zig build
    // test` builds the `exe` artifact, whose `apprt.runtime` is not
    // `embedded`, and Zig only collects tests from containers that are
    // referenced. Until #54 it had no such reference and never compiled in
    // any test build (measured 2026-09-27 by planting a `@compileError` in
    // it: mac, Windows-target and lib-vt test builds never reported it).
    //
    // Only this enum is referenced. The rest of this file is still not
    // compiled by `zig build test`, so a green test run is not evidence that
    // it compiles; `zig build` / `zig build -Demit-macos-app=false` build
    // main_c.zig as the `lib` artifact, and that is what compiles it.
    //
    // ⚠️ The reference has to name this nested enum. `_ = embedded;` only
    // reaches the file's top-level container: measured 2026-08-31, the test
    // count did not move and a deliberately corrupted ghostty.h still passed.
    // With `_ = embedded.PlatformTag;` it adds exactly this one test, and
    // reordering GHOSTTY_PLATFORM_WIN32 before _IOS in ghostty.h failed it
    // with "key ios does not have the same backing int as
    // GHOSTTY_PLATFORM_IOS" (exit 1) -- it does catch an ABI break.
    test "ghostty.h PlatformTag" {
        try lib.checkGhosttyHEnum(PlatformTag, "GHOSTTY_PLATFORM_");
    }
};

/// A C caller's text buffer that is written once and cut to fit, for
/// answers that cannot be asked for twice (`ghostty_app_plugin_test` sends
/// a notification). Tested from `apprt.zig`, the same way `PlatformTag` is.
pub const TextOut = struct {
    /// `text` into `buf`, NUL-terminated, cut to fit without splitting a
    /// UTF-8 sequence.
    pub fn copy(text: []const u8, buf: ?[*]u8, cap: usize) void {
        const b = buf orelse return;
        if (cap == 0) return;
        var n = @min(text.len, cap - 1);
        if (n < text.len) {
            while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
        }
        @memcpy(b[0..n], text[0..n]);
        b[n] = 0;
    }

    test "TextOut fits whole text and NUL" {
        var buf: [8]u8 = @splat(0xAA);
        copy("abc", &buf, buf.len);
        try std.testing.expectEqualStrings("abc", std.mem.sliceTo(&buf, 0));
    }

    test "TextOut cuts on a UTF-8 boundary" {
        // "a" then 设 (3 bytes) then 置: room for 4 bytes plus the NUL
        // would take "a" and all of 设; room for 3 would split 设, so it
        // is left out whole.
        const text = "a\u{8BBE}\u{7F6E}";
        var five: [5]u8 = @splat(0xAA);
        copy(text, &five, five.len);
        try std.testing.expectEqualStrings("a\u{8BBE}", std.mem.sliceTo(&five, 0));

        var four: [4]u8 = @splat(0xAA);
        copy(text, &four, four.len);
        try std.testing.expectEqualStrings("a", std.mem.sliceTo(&four, 0));
    }

    test "TextOut writes nothing into no room" {
        var one: [1]u8 = @splat(0xAA);
        copy("abc", &one, one.len);
        try std.testing.expectEqual(@as(u8, 0), one[0]);
        copy("abc", null, 0);
    }
};

/// The extern structs in this file are the same memory as their C types in
/// `ghostty.h`: the host fills them by the header, the core reads them by
/// these declarations, and both compile whatever the other says. This is
/// what compares them (#48). Before it, the only guard on the Zig side was
/// "Declared after X to match ..." in doc comments; the Rust host's copy
/// has `windows/tools/the-ffi-structs-match-the-header.py`.
///
/// Referenced from `src/apprt.zig`'s `test` block, like `PlatformTag` and
/// for the same reason: nothing else pulls this file into a test build.
pub const HeaderLayout = struct {
    test "ghostty.h ghostty_runtime_config_s" {
        try lib.checkGhosttyHStruct(App.Options, "ghostty_runtime_config_s", .{
            .wakeup = "wakeup_cb",
            .action = "action_cb",
            .read_clipboard = "read_clipboard_cb",
            .confirm_read_clipboard = "confirm_read_clipboard_cb",
            .write_clipboard = "write_clipboard_cb",
            .close_surface = "close_surface_cb",
        });
    }

    test "ghostty.h ghostty_surface_config_s" {
        try lib.checkGhosttyHStruct(Surface.Options, "ghostty_surface_config_s", .{});
    }

    test "ghostty.h ghostty_platform_u" {
        try lib.checkGhosttyHStruct(Platform.C, "ghostty_platform_u", .{});
        try lib.checkGhosttyHStruct(@FieldType(Platform.C, "macos"), "ghostty_platform_macos_s", .{});
        try lib.checkGhosttyHStruct(@FieldType(Platform.C, "ios"), "ghostty_platform_ios_s", .{});
        try lib.checkGhosttyHStruct(@FieldType(Platform.C, "win32"), "ghostty_platform_win32_s", .{});
    }

    test "ghostty.h ghostty_env_var_s" {
        try lib.checkGhosttyHStruct(EnvVar, "ghostty_env_var_s", .{});
    }

    test "ghostty.h ghostty_input_key_s" {
        try lib.checkGhosttyHStruct(CTypes.KeyEvent, "ghostty_input_key_s", .{});
    }

    test "ghostty.h ghostty_surface_size_s" {
        try lib.checkGhosttyHStruct(CTypes.SurfaceSize, "ghostty_surface_size_s", .{});
    }

    test "ghostty.h ghostty_clipboard_content_s" {
        try lib.checkGhosttyHStruct(CTypes.ClipboardContent, "ghostty_clipboard_content_s", .{});
    }

    test "ghostty.h ghostty_clipboard_complete_s" {
        try lib.checkGhosttyHStruct(CTypes.ClipboardComplete, "ghostty_clipboard_complete_s", .{});
    }

    test "ghostty.h ghostty_clipboard_confirm_s" {
        try lib.checkGhosttyHStruct(CTypes.ClipboardConfirm, "ghostty_clipboard_confirm_s", .{});
    }

    test "ghostty.h ghostty_text_s" {
        try lib.checkGhosttyHStruct(CTypes.Text, "ghostty_text_s", .{});
    }

    test "ghostty.h ghostty_point_s" {
        try lib.checkGhosttyHStruct(CTypes.Point, "ghostty_point_s", .{ .coord_tag = "coord" });
    }

    test "ghostty.h ghostty_selection_s" {
        try lib.checkGhosttyHStruct(CTypes.Selection, "ghostty_selection_s", .{
            .tl = "top_left",
            .br = "bottom_right",
        });
    }

    test "ghostty.h ghostty_persona_s" {
        try lib.checkGhosttyHStruct(CTypes.Persona, "ghostty_persona_s", .{});
    }
};

pub const EnvVar = extern struct {
    /// The name of the environment variable.
    key: [*:0]const u8,

    /// The value of the environment variable.
    value: [*:0]const u8,
};

pub const Surface = struct {
    app: *App,
    platform: Platform,
    userdata: ?*anyopaque = null,
    core_surface: CoreSurface,
    content_scale: apprt.ContentScale,
    size: apprt.SurfaceSize,
    cursor_pos: apprt.CursorPos,
    inspector: ?*Inspector = null,

    /// The current title of the surface. The embedded apprt saves this so
    /// that getTitle works without the implementer needing to save it --
    /// and it is what Polter reports (`terminal_list`, chat members, task
    /// owners), so a chosen name has to survive here, not just on screen.
    /// See `apprt.Title`.
    title: apprt.Title = .{},

    /// Surface initialization options.
    pub const Options = extern struct {
        /// The platform that this surface is being initialized for and
        /// the associated platform-specific configuration.
        platform_tag: c_int = 0,
        platform: Platform.C = undefined,

        /// Userdata passed to some of the callbacks.
        userdata: ?*anyopaque = null,

        /// The scale factor of the screen.
        scale_factor: f64 = 1,

        /// The font size to inherit. If 0, default font size will be used.
        font_size: f32 = 0,

        /// The working directory to load into.
        working_directory: ?[*:0]const u8 = null,

        /// The command to run in the new surface. If this is set then
        /// the "wait-after-command" option is also automatically set to true,
        /// since this is used for scripting.
        ///
        /// This command always run in a shell (e.g. via `/bin/sh -c`),
        /// despite Ghostty allowing directly executed commands via config.
        /// This is a legacy thing and we should probably change it in the
        /// future once we have a concrete use case.
        command: ?[*:0]const u8 = null,

        /// Extra environment variables to set for the surface.
        env_vars: ?[*]EnvVar = null,
        env_var_count: usize = 0,

        /// Input to send to the command after it is started.
        initial_input: ?[*:0]const u8 = null,

        /// Wait after the command exits
        wait_after_command: bool = false,

        /// Context for the new surface
        context: apprt.surface.NewSurfaceContext = .window,

        /// True when this surface is being opened to run the chat
        /// interface. Requests arriving from it then count as coming from
        /// the person at the keyboard rather than from a terminal.
        ///
        /// Set by the apprt, because only the apprt knows it opened this
        /// one for that purpose. Nothing a client says can produce it,
        /// which is the point: an agent must not be able to reach user
        /// identity, and an agent can say anything.
        ///
        /// Declared after `context` to match `ghostty_surface_config_s`.
        /// These two are one struct across the C boundary and the order is
        /// the layout.
        poltergeist_chat: bool = false,

        /// An opaque per-pane history handle from a saved project's pane
        /// (`Project.Leaf.history`), or null if this surface is not being
        /// restored from a project. Not interpreted here -- see
        /// `configpkg.Config._history_restore` and `termio/Exec.zig`,
        /// where core knows which shell it is about to spawn and this
        /// gets expanded into `HISTFILE` (bash/zsh) or `fish_history` +
        /// `GHOSTTY_HISTORY_RESTORE_FILE` (fish).
        ///
        /// Declared after `poltergeist_chat` to match `ghostty_surface_config_s`.
        history_restore: ?[*:0]const u8 = null,

        /// The absolute path of a scrollback snapshot saved with this pane
        /// by `ghostty_surface_capture_scrollback`, or null if this surface
        /// is not being restored from a project. Unlike `history_restore`
        /// this *is* just a path: core reads it, and deletes it if it cannot
        /// be read. See `configpkg.Config._scrollback_restore`.
        ///
        /// Declared after `history_restore` to match `ghostty_surface_config_s`.
        scrollback_restore: ?[*:0]const u8 = null,

        /// The surface's size in pixels as the apprt will report it with
        /// `set_size`, or 0 when it does not know yet. See
        /// `apprt/initial_size.zig` for why this is not left to `set_size`.
        ///
        /// Declared last to match `ghostty_surface_config_s`.
        width: u32 = 0,
        height: u32 = 0,
    };

    pub fn init(self: *Surface, app: *App, opts: Options) !void {
        return self.initWithManagedCli(app, opts, null);
    }

    fn initWithManagedCli(self: *Surface, app: *App, opts: Options, managed: ?CoreApp.ManagedCliTab.Claim) !void {
        self.* = .{
            .app = app,
            .platform = try .init(opts.platform_tag, opts.platform),
            .userdata = opts.userdata,
            .core_surface = undefined,
            .content_scale = .{
                .x = @floatCast(opts.scale_factor),
                .y = @floatCast(opts.scale_factor),
            },
            .size = apprt.initial_size.fromApprt(opts.width, opts.height),
            .cursor_pos = .{ .x = -1, .y = -1 },
        };
        // Said once per surface, so a restore that was resized afterwards
        // can be traced to an apprt that did not pass a size (issue #35).
        if (opts.width == 0 or opts.height == 0) {
            log.info("surface starts at the {}x{} placeholder: the apprt passed no size", .{
                self.size.width,
                self.size.height,
            });
        } else {
            log.info("surface starts at {}x{}, the size the apprt passed", .{ self.size.width, self.size.height });
        }

        // Add ourselves to the list of surfaces on the app.
        try app.core_app.addSurface(self);
        errdefer app.core_app.deleteSurface(self);

        // Shallow copy the config so that we can modify it.
        var config = try apprt.surface.newConfig(app.core_app, &app.config, opts.context);
        defer config.deinit();

        if (managed) |claim| {
            const wd = try poltergeistpkg.workdir.check(config.arenaAlloc(), global.io(), claim.cwd);
            var wd_val: configpkg.WorkingDirectory = .{ .path = wd };
            try wd_val.finalize(config.arenaAlloc());
            config.@"working-directory" = wd_val;
        }

        // If we have a working directory from the options then we set it.
        if (opts.working_directory) |c_wd| {
            const wd = std.mem.sliceTo(c_wd, 0);
            if (wd.len > 0) wd: {
                var dir = std.Io.Dir.openDirAbsolute(global.io(), wd, .{}) catch |err| {
                    log.warn(
                        "error opening requested working directory dir={s} err={}",
                        .{ wd, err },
                    );
                    break :wd;
                };
                defer dir.close(global.io());

                const stat = dir.stat(global.io()) catch |err| {
                    log.warn(
                        "failed to stat requested working directory dir={s} err={}",
                        .{ wd, err },
                    );
                    break :wd;
                };

                if (stat.kind != .directory) {
                    log.warn(
                        "requested working directory is not a directory dir={s}",
                        .{wd},
                    );
                    break :wd;
                }

                var wd_val: configpkg.WorkingDirectory = .{ .path = wd };
                if (wd_val.finalize(config.arenaAlloc())) |_| {
                    config.@"working-directory" = wd_val;
                } else |err| {
                    log.warn(
                        "error finalizing working directory config dir={s} err={}",
                        .{ wd_val.path, err },
                    );
                }
            }
        }

        // If we have a command from the options then we set it.
        if (opts.command) |c_command| {
            const cmd = std.mem.sliceTo(c_command, 0);
            if (cmd.len > 0) {
                config.command = .{ .shell = cmd };
                config.@"wait-after-command" = true;
            }
        }

        // If we're restoring a pane from a saved project then pass its
        // opaque history handle through. Not interpreted here -- see
        // `configpkg.Config._history_restore`'s doc comment.
        if (opts.history_restore) |c_restore| {
            const restore = std.mem.sliceTo(c_restore, 0);
            if (restore.len > 0) {
                config._history_restore = try config.arenaAlloc().dupe(u8, restore);
            }
        }

        // A scrollback snapshot saved with the pane, restored by termio.
        if (opts.scrollback_restore) |c_restore| {
            const restore = std.mem.sliceTo(c_restore, 0);
            if (restore.len > 0) {
                config._scrollback_restore = try config.arenaAlloc().dupe(u8, restore);
            }
        }

        // Apply any environment variables that were requested.
        if (opts.env_var_count > 0) {
            const alloc = config.arenaAlloc();
            for (opts.env_vars.?[0..opts.env_var_count]) |env_var| {
                const key = std.mem.sliceTo(env_var.key, 0);
                const value = std.mem.sliceTo(env_var.value, 0);
                try config.env.map.put(
                    alloc,
                    try alloc.dupeZ(u8, key),
                    try alloc.dupeZ(u8, value),
                );
            }
        }

        // If we have an initial input then we set it.
        if (opts.initial_input) |c_input| {
            const alloc = config.arenaAlloc();

            // We need to escape the string because the "raw" field
            // expects a Zig string.
            var buf: std.Io.Writer.Allocating = .init(alloc);
            defer buf.deinit();
            try std.zig.stringEscape(
                std.mem.sliceTo(c_input, 0),
                &buf.writer,
            );

            config.input.list.clearRetainingCapacity();
            try config.input.list.append(
                alloc,
                .{ .raw = try buf.toOwnedSliceSentinel(0) },
            );
        }

        // Wait after command
        if (opts.wait_after_command) {
            config.@"wait-after-command" = true;
        }

        // Initialize our surface right away. We're given a view that is
        // ready to use.
        if (managed) |claim| {
            try self.core_surface.initManagedCli(app.core_app.alloc, &config, app.core_app, app, self, claim.argv);
        } else {
            try self.core_surface.init(app.core_app.alloc, &config, app.core_app, app, self);
        }
        errdefer self.core_surface.deinit();

        // Now that the core surface has an id, tell the app this one is
        // the chat. Failing to record it costs the interface its user
        // identity but must not stop the terminal from opening.
        if (opts.poltergeist_chat) {
            app.core_app.addChatSurface(self.core_surface.id) catch |err| {
                log.warn("could not mark the chat surface err={}", .{err});
            };
        }

        // If our options requested a specific font-size, set that.
        if (opts.font_size != 0) {
            var font_size = self.core_surface.font_size;
            font_size.points = opts.font_size;
            try self.core_surface.setFontSize(font_size);
        }
    }

    pub fn deinit(self: *Surface) void {
        // Shut down our inspector
        self.freeInspector();

        // Free our title
        self.title.deinit(self.app.core_app.alloc);

        // Remove ourselves from the list of known surfaces in the app.
        self.app.core_app.deleteSurface(self);

        // Clean up our core surface so that all the rendering and IO stop.
        self.core_surface.deinit();
    }

    /// Initialize the inspector instance. A surface can only have one
    /// inspector at any given time, so this will return the previous inspector
    /// if it was already initialized.
    pub fn initInspector(self: *Surface) !*Inspector {
        if (self.inspector) |v| return v;

        const alloc = self.app.core_app.alloc;
        const inspector = try alloc.create(Inspector);
        errdefer alloc.destroy(inspector);
        inspector.* = try .init(self);
        self.inspector = inspector;
        return inspector;
    }

    pub fn freeInspector(self: *Surface) void {
        if (self.inspector) |v| {
            v.deinit();
            self.app.core_app.alloc.destroy(v);
            self.inspector = null;
        }
    }

    pub fn core(self: *Surface) *CoreSurface {
        return &self.core_surface;
    }

    pub fn rtApp(self: *const Surface) *App {
        return self.app;
    }

    pub fn close(self: *const Surface, process_alive: bool) void {
        const func = self.app.opts.close_surface orelse {
            log.info("runtime embedder does not support closing a surface", .{});
            return;
        };

        func(self.userdata, process_alive);
    }

    pub fn getContentScale(self: *const Surface) !apprt.ContentScale {
        return self.content_scale;
    }

    pub fn getSize(self: *const Surface) !apprt.SurfaceSize {
        return self.size;
    }

    pub fn getTitle(self: *Surface) ?[:0]const u8 {
        return self.title.current;
    }

    pub fn supportsClipboard(
        self: *const Surface,
        clipboard_type: apprt.Clipboard,
    ) bool {
        return switch (clipboard_type) {
            .standard => true,
            .selection => self.app.opts.supports_selection_clipboard,

            // No embedder can serve the primary selection: the embedding
            // API has no option to declare support for it, and macOS (the
            // only GUI embedder) has no primary selection. The selection
            // flag above covers a distinct custom pasteboard, not this.
            .primary => false,
        };
    }

    pub fn clipboardRequest(
        self: *Surface,
        clipboard_type: apprt.Clipboard,
        state: apprt.ClipboardRequest,
    ) !apprt.ClipboardReadResult {
        // Kitty clipboard writes carry their own contents and read
        // nothing from the clipboard, so they skip the read callback
        // entirely: the request is completed immediately, and a
        // completion that requires confirmation diverts into the
        // apprt confirmation flow just like a read.
        if (state == .kitty_write) {
            // A write to a location the embedder can't serve is
            // rejected before the transaction completes so the caller
            // answers ENOSYS without a permission prompt, matching
            // reads, where the embedder reports an unsupported
            // location from the read callback. The write callback only
            // fires after any prompt, so it is too late to reject.
            if (!self.supportsClipboard(clipboard_type)) return .unsupported;

            const alloc = self.app.core_app.alloc;
            const state_ptr = try alloc.create(apprt.ClipboardRequest);
            errdefer alloc.destroy(state_ptr);
            state_ptr.* = state;
            self.completeKittyClipboardWrite(state_ptr);
            return .started;
        }

        // The representations the read wants served. Text-only
        // requesters ask for the canonical text type; Kitty clipboard
        // reads ask for exactly what the program requested, with
        // text-like aliases normalized so the embedder never has to
        // know about them.
        var mimes_buf: [terminal.kitty.clipboard.max_read_mimes][*:0]const u8 = undefined;
        const mimes: []const [*:0]const u8 = switch (state) {
            .paste, .osc_52_read => &.{"text/plain"},

            // A mode 5522 paste event only lists types and must not read
            // any clipboard data.
            .list => &.{},

            .kitty_read => |kitty| mimes: {
                assert(kitty.mimes.len <= mimes_buf.len);
                for (kitty.mimes, mimes_buf[0..kitty.mimes.len]) |mime, *dst| {
                    dst.* = if (terminal.clipboard.isTextMime(mime))
                        "text/plain"
                    else
                        mime.ptr;
                }
                break :mimes mimes_buf[0..kitty.mimes.len];
            },

            // Handled above.
            .kitty_write => unreachable,

            // No clipboard write code paths travel through this function
            .osc_52_write => unreachable,
        };
        const list = switch (state) {
            // Paste events need the full MIME listing without reading any
            // representation. Kitty reads only ask for it when requested.
            .list => true,
            .kitty_read => |kitty| kitty.list,
            else => false,
        };

        // We need to allocate to get a pointer to store our clipboard request
        // so that it is stable until the read_clipboard callback and call
        // complete_clipboard_request. This sucks but clipboard requests aren't
        // high throughput so it's probably fine.
        const alloc = self.app.core_app.alloc;
        const state_ptr = try alloc.create(apprt.ClipboardRequest);
        errdefer alloc.destroy(state_ptr);
        state_ptr.* = state;

        const result = self.app.opts.read_clipboard(
            self.userdata,
            @intCast(@intFromEnum(clipboard_type)),
            state_ptr,
            mimes.ptr,
            mimes.len,
            list,
        );

        // Only a started request completes later and keeps the state.
        if (result != .started) alloc.destroy(state_ptr);
        return result;
    }

    /// Complete a Kitty clipboard protocol write request. The apprt
    /// contributes nothing to the completion (the authoritative
    /// contents live in the request itself), but a completion that
    /// requires confirmation diverts into the confirm callback, which
    /// keeps the state alive for the asynchronous prompt.
    fn completeKittyClipboardWrite(
        self: *Surface,
        state: *apprt.ClipboardRequest,
    ) void {
        const alloc = self.app.core_app.alloc;
        const kitty = state.kitty_write;

        self.core_surface.completeClipboardRequest(
            state.*,
            .{},
        ) catch |err| switch (err) {
            error.UnauthorizedPaste => {
                // Convert the would-be contents so the permission
                // prompt can display exactly what would be written.
                var stack = std.heap.stackFallback(1024, alloc);
                const conv_alloc = stack.get();
                const contents = conv_alloc.alloc(
                    CAPI.ClipboardContent,
                    kitty.contents.len,
                ) catch |alloc_err| {
                    log.err("error confirming clipboard request err={}", .{alloc_err});
                    self.core_surface.denyClipboardRequest(state.*);
                    alloc.destroy(state);
                    return;
                };
                defer conv_alloc.free(contents);
                for (kitty.contents, contents) |src, *dst| dst.* = .{
                    .mime = src.mime,
                    .data = src.data.ptr,
                    .len = src.data.len,
                };

                self.app.opts.confirm_read_clipboard(
                    self.userdata,
                    &.{
                        .contents = contents.ptr,
                        .contents_len = contents.len,
                        .available = null,
                        .available_len = 0,
                        .name = if (kitty.name.len > 0) kitty.name.ptr else null,
                        .can_remember = kitty.pw.len > 0,
                    },
                    state,
                    state.*,
                );

                return;
            },

            else => log.err("error completing clipboard request err={}", .{err}),
        };

        // We don't defer this because the clipboard confirmation route
        // preserves the clipboard request.
        alloc.destroy(state);
    }

    fn completeClipboardRequest(
        self: *Surface,
        complete: *const CAPI.ClipboardComplete,
        state: *apprt.ClipboardRequest,
    ) void {
        const alloc = self.app.core_app.alloc;

        // Convert the C representations to the core types. Everything
        // remains borrowed from the caller for the duration of the call.
        var stack = std.heap.stackFallback(1024, alloc);
        const conv_alloc = stack.get();

        const raw_contents: []const CAPI.ClipboardContent =
            if (complete.contents) |v| v[0..complete.contents_len] else &.{};
        const contents = conv_alloc.alloc(
            terminal.clipboard.Content,
            raw_contents.len,
        ) catch |err| {
            log.err("error completing clipboard request err={}", .{err});
            alloc.destroy(state);
            return;
        };
        defer conv_alloc.free(contents);
        for (raw_contents, contents) |raw, *content| content.* = .{
            .mime = std.mem.sliceTo(raw.mime, 0),
            .data = raw.data[0..raw.len],
        };

        const raw_available: []const [*:0]const u8 =
            if (complete.available) |v| v[0..complete.available_len] else &.{};
        const available = conv_alloc.alloc(
            []const u8,
            raw_available.len,
        ) catch |err| {
            log.err("error completing clipboard request err={}", .{err});
            alloc.destroy(state);
            return;
        };
        defer conv_alloc.free(available);
        for (raw_available, available) |raw, *mime| {
            mime.* = std.mem.sliceTo(raw, 0);
        }

        // Attempt to complete the request, but we may request
        // confirmation.
        self.core_surface.completeClipboardRequest(state.*, .{
            .contents = contents,
            .available = available,
            .confirmed = complete.confirmed,
            .remember = complete.remember,
        }) catch |err| switch (err) {
            error.UnsafePaste,
            error.UnauthorizedPaste,
            => {
                // Session grant information for the permission prompt,
                // carried only by Kitty clipboard protocol requests.
                const name: ?[*:0]const u8, const can_remember: bool = switch (state.*) {
                    inline .kitty_read, .kitty_write => |kitty| .{
                        if (kitty.name.len > 0) kitty.name.ptr else null,
                        kitty.pw.len > 0,
                    },
                    else => .{ null, false },
                };

                self.app.opts.confirm_read_clipboard(
                    self.userdata,
                    &.{
                        .contents = complete.contents,
                        .contents_len = complete.contents_len,
                        .available = complete.available,
                        .available_len = complete.available_len,
                        .name = name,
                        .can_remember = can_remember,
                    },
                    state,
                    state.*,
                );

                return;
            },

            else => log.err("error completing clipboard request err={}", .{err}),
        };

        // We don't defer this because the clipboard confirmation route
        // preserves the clipboard request.
        alloc.destroy(state);
    }

    fn denyClipboardRequest(
        self: *Surface,
        state: *apprt.ClipboardRequest,
    ) void {
        self.core_surface.denyClipboardRequest(state.*);
        self.app.core_app.alloc.destroy(state);
    }

    pub fn setClipboard(
        self: *const Surface,
        clipboard_type: apprt.Clipboard,
        contents: []const apprt.ClipboardContent,
        confirm: bool,
    ) !void {
        const alloc = self.app.core_app.alloc;
        const array = try alloc.alloc(CAPI.ClipboardContent, contents.len);
        defer alloc.free(array);
        for (contents, 0..) |content, i| {
            array[i] = .{
                .mime = content.mime,
                .data = content.data.ptr,
                .len = content.data.len,
            };
        }

        self.app.opts.write_clipboard(
            self.userdata,
            @intCast(@intFromEnum(clipboard_type)),
            array.ptr,
            array.len,
            confirm,
        );
    }

    pub fn getCursorPos(self: *const Surface) !apprt.CursorPos {
        return self.cursor_pos;
    }

    pub fn refresh(self: *Surface) void {
        self.core_surface.refreshCallback() catch |err| {
            log.err("error in refresh callback err={}", .{err});
            return;
        };
    }

    pub fn draw(self: *Surface) void {
        self.core_surface.draw() catch |err| {
            log.err("error in draw err={}", .{err});
            return;
        };
    }

    pub fn updateContentScale(self: *Surface, x: f64, y: f64) void {
        // We are an embedded API so the caller can send us all sorts of
        // garbage. We want to make sure that the float values are valid
        // and we don't want to support fractional scaling below 1.
        const x_scaled = @max(1, if (std.math.isNan(x)) 1 else x);
        const y_scaled = @max(1, if (std.math.isNan(y)) 1 else y);

        self.content_scale = .{
            .x = @floatCast(x_scaled),
            .y = @floatCast(y_scaled),
        };

        self.core_surface.contentScaleCallback(self.content_scale) catch |err| {
            log.err("error in content scale callback err={}", .{err});
            return;
        };
    }

    pub fn updateSize(self: *Surface, width: u32, height: u32) void {
        // Runtimes sometimes generate superfluous resize events even
        // if the size did not actually change (SwiftUI). We check
        // that the size actually changed from what we last recorded
        // since resizes are expensive.
        if (self.size.width == width and self.size.height == height) return;

        self.size = .{
            .width = width,
            .height = height,
        };

        // Call the primary callback.
        self.core_surface.sizeCallback(self.size) catch |err| {
            log.err("error in size callback err={}", .{err});
            return;
        };
    }

    pub fn colorSchemeCallback(self: *Surface, scheme: apprt.ColorScheme) void {
        self.core_surface.colorSchemeCallback(scheme) catch |err| {
            log.err("error setting color scheme err={}", .{err});
            return;
        };
    }

    pub fn mouseButtonCallback(
        self: *Surface,
        action: input.MouseButtonState,
        button: input.MouseButton,
        mods: input.Mods,
    ) bool {
        return self.core_surface.mouseButtonCallback(action, button, mods) catch |err| {
            log.err("error in mouse button callback err={}", .{err});
            return false;
        };
    }

    pub fn mousePressureCallback(
        self: *Surface,
        stage: input.MousePressureStage,
        pressure: f64,
    ) void {
        self.core_surface.mousePressureCallback(stage, pressure) catch |err| {
            log.err("error in mouse pressure callback err={}", .{err});
            return;
        };
    }

    pub fn scrollCallback(
        self: *Surface,
        xoff: f64,
        yoff: f64,
        mods: input.ScrollMods,
    ) void {
        self.core_surface.scrollCallback(xoff, yoff, mods) catch |err| {
            log.err("error in scroll callback err={}", .{err});
            return;
        };
    }

    pub fn cursorPosCallback(
        self: *Surface,
        x: f64,
        y: f64,
        mods: input.Mods,
    ) void {
        // Convert our unscaled x/y to scaled.
        const pos = self.cursorPosToPixels(.{
            .x = @floatCast(x),
            .y = @floatCast(y),
        }) catch |err| {
            log.err(
                "error converting cursor pos to scaled pixels in cursor pos callback err={}",
                .{err},
            );
            return;
        };

        // There are cases where the platform reports a mouse motion event
        // without the cursor actually moving. For example, on macOS, updating
        // the window title can trigger a phantom mouse-move event at the same
        // coordinates. This can cause the mouse to incorrectly unhide when
        // mouse-hide-while-typing is enabled (commonly seen with TUI apps
        // like Zellij that frequently update the title). To prevent incorrect
        // behavior, we only continue with callback logic if the cursor has
        // actually moved.
        if (@abs(self.cursor_pos.x - pos.x) < 1 and
            @abs(self.cursor_pos.y - pos.y) < 1) return;

        self.cursor_pos = pos;

        self.core_surface.cursorPosCallback(self.cursor_pos, mods) catch |err| {
            log.err("error in cursor pos callback err={}", .{err});
            return;
        };
    }

    pub fn preeditCallback(self: *Surface, preedit_: ?[]const u8) void {
        _ = self.core_surface.preeditCallback(preedit_) catch |err| {
            log.err("error in preedit callback err={}", .{err});
            return;
        };
    }

    pub fn textCallback(self: *Surface, text: []const u8) void {
        // The host's text entry: an input method's committed text, and
        // anything else the person put in without a key.
        _ = self.core_surface.textFromPerson(text) catch |err| {
            log.err("error in key callback err={}", .{err});
            return;
        };
    }

    pub fn focusCallback(self: *Surface, focused: bool) void {
        self.core_surface.focusCallback(focused) catch |err| {
            log.err("error in focus callback err={}", .{err});
            return;
        };
    }

    pub fn occlusionCallback(self: *Surface, visible: bool) void {
        self.core_surface.occlusionCallback(visible) catch |err| {
            log.err("error in occlusion callback err={}", .{err});
            return;
        };
    }

    fn queueInspectorRender(self: *Surface) void {
        _ = self.app.performAction(
            .{ .surface = &self.core_surface },
            .render_inspector,
            {},
        ) catch |err| {
            log.err("error rendering the inspector err={}", .{err});
            return;
        };
    }

    pub fn newSurfaceOptions(self: *const Surface, context: apprt.surface.NewSurfaceContext) apprt.Surface.Options {
        const font_size: f32 = font_size: {
            if (!self.app.config.@"window-inherit-font-size") break :font_size 0;
            break :font_size self.core_surface.font_size.points;
        };

        const working_directory: ?[*:0]const u8 = wd: {
            if (!apprt.surface.shouldInheritWorkingDirectory(context, &self.app.config)) break :wd null;
            const cwd = self.core_surface.pwd(self.app.core_app.alloc) catch null orelse break :wd null;
            defer self.app.core_app.alloc.free(cwd);
            break :wd self.app.core_app.alloc.dupeZ(u8, cwd) catch null;
        };

        return .{
            .font_size = font_size,
            .working_directory = working_directory,
            .context = context,
        };
    }

    pub fn defaultTermioEnv(self: *const Surface) !std.process.Environ.Map {
        _ = self;
        var env = try global.environMap();
        errdefer env.deinit();

        if (comptime builtin.target.os.tag.isDarwin()) {
            if (env.get("__XCODE_BUILT_PRODUCTS_DIR_PATHS") != null) {
                _ = env.orderedRemove("__XCODE_BUILT_PRODUCTS_DIR_PATHS");
                _ = env.orderedRemove("__XPC_DYLD_LIBRARY_PATH");
                _ = env.orderedRemove("DYLD_FRAMEWORK_PATH");
                _ = env.orderedRemove("DYLD_INSERT_LIBRARIES");
                _ = env.orderedRemove("DYLD_LIBRARY_PATH");
                _ = env.orderedRemove("LD_LIBRARY_PATH");
                _ = env.orderedRemove("SECURITYSESSIONID");
                _ = env.orderedRemove("XPC_SERVICE_NAME");
            }

            // Remove this so that running `ghostty` within Ghostty works.
            _ = env.orderedRemove("GHOSTTY_MAC_LAUNCH_SOURCE");

            // If we were launched from the desktop then we want to
            // remove the LANGUAGE env var so that we don't inherit
            // our translation settings for Ghostty. If we aren't from
            // the desktop then we didn't set our LANGUAGE var so we
            // don't need to remove it.
            if (internal_os.launchedFromDesktop()) _ = env.orderedRemove("LANGUAGE");
        }

        return env;
    }

    /// The cursor position from the host directly is in screen coordinates but
    /// all our interface works in pixels.
    fn cursorPosToPixels(self: *const Surface, pos: apprt.CursorPos) !apprt.CursorPos {
        const scale = try self.getContentScale();
        return .{ .x = pos.x * scale.x, .y = pos.y * scale.y };
    }
};

/// Inspector is the state required for the terminal inspector. A terminal
/// inspector is 1:1 with a Surface.
pub const Inspector = struct {
    const cimgui = @import("dcimgui");

    surface: *Surface,
    ig_ctx: *cimgui.c.ImGuiContext,
    backend: ?Backend = null,
    content_scale: f64 = 1,

    /// Our previous instant used to calculate delta time for animations.
    instant: ?std.Io.Timestamp = null,

    const Backend = enum {
        metal,
        opengl3,

        pub fn deinit(self: Backend) void {
            switch (self) {
                .metal => if (builtin.target.os.tag.isDarwin()) cimgui.ImGui_ImplMetal_Shutdown(),
                .opengl3 => if (!builtin.target.os.tag.isDarwin()) cimgui.ImGui_ImplOpenGL3_ShutdownWithLoaderCleanup(),
            }
        }
    };

    pub fn init(surface: *Surface) !Inspector {
        const ig_ctx = cimgui.c.ImGui_CreateContext(null) orelse return error.OutOfMemory;
        errdefer cimgui.c.ImGui_DestroyContext(ig_ctx);
        cimgui.c.ImGui_SetCurrentContext(ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
        io.BackendPlatformName = "ghostty_embedded";

        // Setup our core inspector
        CoreInspector.setup();
        surface.core_surface.activateInspector() catch |err| {
            log.err("failed to activate inspector err={}", .{err});
        };

        return .{
            .surface = surface,
            .ig_ctx = ig_ctx,
        };
    }

    pub fn deinit(self: *Inspector) void {
        self.surface.core_surface.deactivateInspector();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        if (self.backend) |v| v.deinit();
        cimgui.c.ImGui_DestroyContext(self.ig_ctx);
    }

    /// Queue a render for the next frame.
    pub fn queueRender(self: *Inspector) void {
        self.surface.queueInspectorRender();
    }

    /// Initialize the inspector for a metal backend.
    pub fn initMetal(self: *Inspector, device: objc.Object) bool {
        defer device.msgSend(void, objc.sel("release"), .{});
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);

        if (self.backend) |v| {
            v.deinit();
            self.backend = null;
        }

        if (!cimgui.ImGui_ImplMetal_Init(device.value)) {
            log.warn("failed to initialize metal backend", .{});
            return false;
        }
        self.backend = .metal;

        log.debug("initialized metal backend", .{});
        return true;
    }

    pub fn renderMetal(
        self: *Inspector,
        command_buffer: objc.Object,
        desc: objc.Object,
    ) !void {
        defer {
            command_buffer.msgSend(void, objc.sel("release"), .{});
            desc.msgSend(void, objc.sel("release"), .{});
        }
        assert(self.backend == .metal);
        //log.debug("render", .{});

        // Setup our imgui frame. We need to render multiple frames to ensure
        // ImGui completes all its state processing. I don't know how to fix
        // this.
        for (0..2) |_| {
            cimgui.ImGui_ImplMetal_NewFrame(desc.value);
            try self.newFrame();
            cimgui.c.ImGui_NewFrame();

            // Build our UI
            render: {
                const surface = &self.surface.core_surface;
                const inspector = surface.inspector orelse break :render;
                inspector.render(surface);
            }

            // Render
            cimgui.c.ImGui_Render();
        }

        // MTLRenderCommandEncoder
        const encoder = command_buffer.msgSend(
            objc.Object,
            objc.sel("renderCommandEncoderWithDescriptor:"),
            .{desc.value},
        );
        defer encoder.msgSend(void, objc.sel("endEncoding"), .{});
        cimgui.ImGui_ImplMetal_RenderDrawData(
            cimgui.c.ImGui_GetDrawData(),
            command_buffer.value,
            encoder.value,
        );
    }

    /// Initialize the inspector for an OpenGL3 backend. The caller must
    /// have already made the inspector's GL context current.
    pub fn initOpenGL(self: *Inspector) bool {
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);

        if (self.backend) |v| {
            v.deinit();
            self.backend = null;
        }

        if (!cimgui.ImGui_ImplOpenGL3_Init(null)) {
            log.warn("failed to initialize opengl3 backend", .{});
            return false;
        }
        self.backend = .opengl3;

        log.debug("initialized opengl3 backend", .{});
        return true;
    }

    /// Render the inspector using the OpenGL3 backend. The caller must
    /// have already made the inspector's GL context current and must
    /// swap buffers itself after this returns.
    pub fn renderOpenGL(self: *Inspector) !void {
        assert(self.backend == .opengl3);

        // Setup our imgui frame. We need to render multiple frames to ensure
        // ImGui completes all its state processing. I don't know how to fix
        // this.
        for (0..2) |_| {
            cimgui.ImGui_ImplOpenGL3_NewFrame();
            try self.newFrame();
            cimgui.c.ImGui_NewFrame();

            // Build our UI
            render: {
                const surface = &self.surface.core_surface;
                const inspector = surface.inspector orelse break :render;
                inspector.render(surface);
            }

            // Render
            cimgui.c.ImGui_Render();
        }

        cimgui.ImGui_ImplOpenGL3_RenderDrawData(cimgui.c.ImGui_GetDrawData());
    }

    pub fn updateContentScale(self: *Inspector, x: f64, y: f64) void {
        _ = y;
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);

        // Cache our scale because we use it for cursor position calculations.
        self.content_scale = x;

        // Setup a new style and scale it appropriately. We must use the
        // ImGuiStyle constructor to get proper default values (e.g.,
        // CurveTessellationTol) rather than zero-initialized values.
        var style: cimgui.c.ImGuiStyle = undefined;
        cimgui.ext.ImGuiStyle_ImGuiStyle(&style);
        cimgui.c.ImGuiStyle_ScaleAllSizes(&style, @floatCast(x));
        const active_style = cimgui.c.ImGui_GetStyle();
        active_style.* = style;
    }

    pub fn updateSize(self: *Inspector, width: u32, height: u32) void {
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
        io.DisplaySize = .{ .x = @floatFromInt(width), .y = @floatFromInt(height) };
    }

    pub fn mouseButtonCallback(
        self: *Inspector,
        action: input.MouseButtonState,
        button: input.MouseButton,
        mods: input.Mods,
    ) void {
        _ = mods;

        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();

        const imgui_button = switch (button) {
            .left => cimgui.c.ImGuiMouseButton_Left,
            .middle => cimgui.c.ImGuiMouseButton_Middle,
            .right => cimgui.c.ImGuiMouseButton_Right,
            else => return, // unsupported
        };

        cimgui.c.ImGuiIO_AddMouseButtonEvent(io, imgui_button, action == .press);
    }

    pub fn scrollCallback(
        self: *Inspector,
        xoff: f64,
        yoff: f64,
        mods: input.ScrollMods,
    ) void {
        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();

        // For precision scrolling (trackpads), the values are in pixels which
        // scroll way too fast. Scale them down to approximate discrete wheel
        // notches. imgui expects 1.0 to scroll ~5 lines of text.
        const scale: f64 = if (mods.precision) 0.1 else 1.0;
        cimgui.c.ImGuiIO_AddMouseWheelEvent(
            io,
            @floatCast(xoff * scale),
            @floatCast(yoff * scale),
        );
    }

    pub fn cursorPosCallback(self: *Inspector, x: f64, y: f64) void {
        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
        cimgui.c.ImGuiIO_AddMousePosEvent(
            io,
            @floatCast(x * self.content_scale),
            @floatCast(y * self.content_scale),
        );
    }

    pub fn focusCallback(self: *Inspector, focused: bool) void {
        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
        cimgui.c.ImGuiIO_AddFocusEvent(io, focused);
    }

    pub fn textCallback(self: *Inspector, text: [:0]const u8) void {
        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
        cimgui.c.ImGuiIO_AddInputCharactersUTF8(io, text.ptr);
    }

    pub fn keyCallback(
        self: *Inspector,
        action: input.Action,
        key: input.Key,
        mods: input.Mods,
    ) !void {
        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();

        // Update all our modifiers
        cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftShift, mods.shift);
        cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftCtrl, mods.ctrl);
        cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftAlt, mods.alt);
        cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftSuper, mods.super);

        // Send our keypress
        if (key.imguiKey()) |imgui_key| {
            cimgui.c.ImGuiIO_AddKeyEvent(
                io,
                imgui_key,
                action == .press or action == .repeat,
            );
        }
    }

    fn newFrame(self: *Inspector) !void {
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();

        // Determine our delta time
        const now: std.Io.Timestamp = .now(global.io(), .awake);
        io.DeltaTime = if (self.instant) |prev| delta: {
            const since_ns: f64 = @floatFromInt(prev.durationTo(now).toNanoseconds());
            const ns_per_s: f64 = @floatFromInt(std.time.ns_per_s);
            const since_s: f32 = @floatCast(since_ns / ns_per_s);
            break :delta @max(0.00001, since_s);
        } else (1.0 / 60.0);
        self.instant = now;
    }
};

/// The extern structs the C API passes across the boundary. Kept out of
/// `CAPI` because naming anything in `CAPI` analyses its `export fn`s,
/// which do not compile in a test build (whose apprt is not this one);
/// `HeaderLayout` needs to name these. `CAPI` aliases each of them.
pub const CTypes = struct {
    /// This is the same as Surface.KeyEvent but this is the raw C API version.
    pub const KeyEvent = extern struct {
        action: input.Action,
        mods: c_int,
        consumed_mods: c_int,
        keycode: u32,
        text: ?[*:0]const u8,
        unshifted_codepoint: u32,
        composing: bool,

        /// Convert to Zig key event.
        fn keyEvent(self: KeyEvent) App.KeyEvent {
            return .{
                .action = self.action,
                .mods = @bitCast(@as(
                    input.Mods.Backing,
                    @truncate(@as(c_uint, @bitCast(self.mods))),
                )),
                .consumed_mods = @bitCast(@as(
                    input.Mods.Backing,
                    @truncate(@as(c_uint, @bitCast(self.consumed_mods))),
                )),
                .keycode = self.keycode,
                .text = if (self.text) |ptr| std.mem.sliceTo(ptr, 0) else null,
                .unshifted_codepoint = self.unshifted_codepoint,
                .composing = self.composing,
            };
        }
    };

    pub const SurfaceSize = extern struct {
        columns: u16,
        rows: u16,
        width_px: u32,
        height_px: u32,
        cell_width_px: u32,
        cell_height_px: u32,
    };

    // ghostty_clipboard_content_s
    //
    // One representation of clipboard contents. The data is binary-safe
    // and its length is explicit; it is not sentinel-terminated.
    pub const ClipboardContent = extern struct {
        mime: [*:0]const u8,
        data: [*]const u8,
        len: usize,
    };

    // ghostty_clipboard_complete_s
    //
    // The payload for completing a clipboard read request. See
    // Surface.CompleteClipboard for the field documentation.
    pub const ClipboardComplete = extern struct {
        contents: ?[*]const ClipboardContent,
        contents_len: usize,
        available: ?[*]const [*:0]const u8,
        available_len: usize,
        confirmed: bool,
        remember: bool,
    };

    // ghostty_clipboard_confirm_s
    //
    // The payload of a clipboard read confirmation request: the
    // would-be completion contents plus the information shown in the
    // permission prompt. All memory is borrowed for the duration of
    // the confirm_read_clipboard callback.
    pub const ClipboardConfirm = extern struct {
        contents: ?[*]const ClipboardContent,
        contents_len: usize,
        available: ?[*]const [*:0]const u8,
        available_len: usize,

        /// The human friendly name of the requesting program for the
        /// prompt, null when the protocol doesn't carry one.
        name: ?[*:0]const u8,

        /// True when the user's decision may be remembered as a
        /// session grant, reported back through the completion's
        /// remember field.
        can_remember: bool,
    };

    // ghostty_text_s
    pub const Text = extern struct {
        tl_px_x: f64,
        tl_px_y: f64,
        offset_start: u32,
        offset_len: u32,
        text: ?[*:0]const u8,
        text_len: usize,

        pub fn deinit(self: *Text) void {
            if (self.text) |ptr| {
                global.alloc().free(ptr[0..self.text_len :0]);
            }
        }
    };

    // ghostty_point_s
    pub const Point = extern struct {
        tag: Tag,
        coord_tag: CoordTag,
        x: u32,
        y: u32,

        const Tag = enum(c_int) {
            active = 0,
            viewport = 1,
            screen = 2,
            history = 3,
        };

        const CoordTag = enum(c_int) {
            exact = 0,
            top_left = 1,
            bottom_right = 2,
        };

        fn pin(
            self: Point,
            screen: *const terminal.Screen,
        ) ?terminal.Pin {
            // The core point tag.
            const tag: terminal.point.Tag = switch (self.tag) {
                inline else => |tag| @field(
                    terminal.point.Tag,
                    @tagName(tag),
                ),
            };

            // Clamp our point to the screen bounds.
            const clamped_x = @min(self.x, screen.pages.cols -| 1);
            const clamped_y = @min(self.y, screen.pages.rows -| 1);

            return switch (self.coord_tag) {
                // Exact coordinates require a specific pin.
                .exact => exact: {
                    const pt_x = std.math.cast(
                        terminal.size.CellCountInt,
                        clamped_x,
                    ) orelse std.math.maxInt(terminal.size.CellCountInt);

                    const pt: terminal.Point = switch (tag) {
                        inline else => |v| @unionInit(
                            terminal.Point,
                            @tagName(v),
                            .{ .x = pt_x, .y = clamped_y },
                        ),
                    };

                    break :exact screen.pages.pin(pt) orelse null;
                },

                .top_left => screen.pages.getTopLeft(tag),

                .bottom_right => screen.pages.getBottomRight(tag),
            };
        }
    };

    // ghostty_selection_s
    pub const Selection = extern struct {
        tl: Point,
        br: Point,
        rectangle: bool,

        fn core(
            self: Selection,
            screen: *const terminal.Screen,
        ) ?terminal.Selection {
            return .{
                .bounds = .{ .untracked = .{
                    .start = self.tl.pin(screen) orelse return null,
                    .end = self.br.pin(screen) orelse return null,
                } },
                .rectangle = self.rectangle,
            };
        }
    };

    /// Sync with: ghostty_persona_s
    pub const Persona = extern struct {
        key: [*:0]const u8,
        name: [*:0]const u8,
    };
};

// C API
pub const CAPI = struct {
    // The extern structs of the C API live in `CTypes`, outside this
    // container, so that a test can name them without analysing the
    // exports in here. See `HeaderLayout`.
    const KeyEvent = CTypes.KeyEvent;
    const SurfaceSize = CTypes.SurfaceSize;
    const ClipboardContent = CTypes.ClipboardContent;
    const ClipboardComplete = CTypes.ClipboardComplete;
    const ClipboardConfirm = CTypes.ClipboardConfirm;
    const Text = CTypes.Text;
    const Point = CTypes.Point;
    const Selection = CTypes.Selection;

    // Reference the conditional exports based on target platform
    // so they're included in the C API.
    comptime {
        if (builtin.target.os.tag.isDarwin()) {
            _ = Darwin;
        } else {
            _ = OpenGL3;
        }
    }

    /// Create a new app.
    export fn ghostty_app_new(
        opts: *const apprt.runtime.App.Options,
        config: *const Config,
    ) ?*App {
        return app_new_(opts, config) catch |err| {
            log.err("error initializing app err={}", .{err});
            return null;
        };
    }

    fn app_new_(
        opts: *const apprt.runtime.App.Options,
        config: *const Config,
    ) !*App {
        const core_app = try CoreApp.create(global.alloc());
        errdefer core_app.destroy();

        // Create our runtime app
        var app = try global.alloc().create(App);
        errdefer global.alloc().destroy(app);
        try app.init(core_app, config, opts.*);
        errdefer app.terminate();

        return app;
    }

    /// Tick the event loop. This should be called whenever the "wakeup"
    /// callback is invoked for the runtime.
    export fn ghostty_app_tick(v: *App) void {
        v.core_app.tick(v) catch |err| {
            log.err("error app tick err={}", .{err});
        };
    }

    /// Return the userdata associated with the app.
    export fn ghostty_app_userdata(v: *App) ?*anyopaque {
        return v.opts.userdata;
    }

    /// The personas the user has defined, for building a menu from.
    ///
    /// **Copies what fits and returns the real total**, so a caller asks
    /// with `cap = 0` first and allocates once. `buf` may be null when `cap`
    /// is zero; a null `buf` with a non-zero `cap` is treated as zero rather
    /// than written through. Truncating in silence is the thing this shape
    /// exists to avoid -- the same rule `PoltergeistLayout.Out` states for
    /// its own buffer.
    ///
    /// The strings belong to the core and are valid until the next call or
    /// the next write to the role library (a save in its window, or a
    /// supervisor's `role_put`); copy them before doing anything else.
    ///
    /// ⚠️ **Zero is an answer, not an absence.** Zero personas and "the
    /// file has not been read" are different things and the interface has
    /// to tell them apart; that distinction is the `stale` field on
    /// `ghostty_surface_persona_face`, not a count of nothing here.
    export fn ghostty_app_personas(
        app: *App,
        buf: ?[*]Persona,
        cap: usize,
    ) usize {
        app.core_app.ensurePersonas();
        const names = app.core_app.personas.names;

        if (buf) |b| {
            const n = @min(names.len, cap);
            for (names[0..n], 0..) |pair, i| {
                b[i] = .{ .key = pair.key.ptr, .name = pair.name.ptr };
            }
        }
        return names.len;
    }

    const Persona = CTypes.Persona;

    /// What this terminal is actually handing out right now, as JSON.
    ///
    /// JSON rather than a struct because the shape is a list of lists whose
    /// lengths are the user's -- `a string is a conduit; a struct would be a
    /// claim`, which is the reasoning `PoltergeistLayout` already wrote down
    /// for its own spec.
    ///
    /// Returns the byte count **without** the terminating NUL. When it fits,
    /// one NUL is written after it, so a caller may read it by length or as
    /// a C string. When it does not fit, nothing is NUL-terminated and the
    /// return value is still the real length, for the retry.
    export fn ghostty_surface_persona_face(
        surface: *Surface,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const app = surface.core_surface.app;
        app.ensurePersonas();

        const id = surface.core_surface.id;
        const present = if (app.poltergeist_server) |*srv|
            srv.agentPresent(id)
        else
            false;

        // Rendered into a scratch buffer and then copied, because the
        // caller may have asked with `cap = 0` purely to learn the length.
        // Writing straight into their buffer would mean either refusing
        // that question or rendering twice.
        var out: std.Io.Writer.Allocating = .init(app.alloc);
        defer out.deinit();
        app.personas.writeFaceJson(&out.writer, id, present) catch {
            // A face we cannot render is not an empty face -- drawing "you
            // have nothing" would be a lie the interface cannot detect.
            //
            // ⚠️ **But `stale` alone is not the right answer either, and
            // that was this function's first version.** `stale` means
            // "nobody has read it yet", which is a state that fixes itself;
            // a render that threw is a bug that never will. Sharing one
            // flag between them leaves the user reading a mild "nothing has
            // reported which personas exist yet" and waiting forever for
            // something that is not coming. So the failure names itself,
            // and an interface that does not recognise `render` shows the
            // sentence rather than guessing.
            const fallback =
                \\{"stale":true,"error":"the persona face could not be rendered","error_kind":"render"}
            ;
            if (buf) |b| if (fallback.len + 1 <= cap) {
                @memcpy(b[0..fallback.len], fallback);
                b[fallback.len] = 0;
            };
            return fallback.len;
        };

        const json = out.written();
        if (buf) |b| if (json.len + 1 <= cap) {
            @memcpy(b[0..json.len], json);
            b[json.len] = 0;
        };
        return json.len;
    }

    /// What is installed on this machine that a persona does not cover, as
    /// JSON. Read only: Polter lists these so the user can see where a
    /// persona stops, and changes none of them.
    ///
    /// Same buffer rule as `ghostty_surface_persona_face`.
    ///
    /// ⚠️ **`stale` is not the same as an empty list**, and an interface
    /// that collapses them tells the user this machine has nothing
    /// installed. Until the scan behind this is wired up it is always
    /// `true`.
    export fn ghostty_app_persona_hosts(
        app: *App,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        _ = app;
        const json =
            \\{"stale":true,"hosts":[]}
        ;
        if (buf) |b| if (json.len + 1 <= cap) {
            @memcpy(b[0..json.len], json);
            b[json.len] = 0;
        };
        return json.len;
    }

    /// The control room's snapshot, as JSON: everything it draws, already
    /// sorted and counted (`src/poltergeist/ControlRoom.zig` has the shape).
    /// Same buffer rule as `ghostty_surface_persona_face`.
    ///
    /// **Fetch it on `GHOSTTY_ACTION_CONTROL_ROOM_CHANGED` and at no other
    /// time.** It changes only then, so there is nothing a timer would
    /// find. Zero bytes means no snapshot has been worked out yet -- the
    /// first tick has not happened -- which is not the same as an empty
    /// control room, and an apprt should draw nothing rather than that.
    export fn ghostty_app_control_snapshot(
        app: *App,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        return copyJsonOut(app.core_app.controlSnapshotJson(), buf, cap);
    }

    /// Something the person did in the control room: one JSON request
    /// (`src/poltergeist/ControlAct.zig` has them, and every refusal). False,
    /// with the refusal's name in `err`, when it was not done -- and then
    /// nothing was: no key reached any terminal.
    ///
    /// The request does not say who is asking. Calling this *is* being the
    /// person at the control room, which is why it is an export and not a
    /// tool: an agent has no way to reach it.
    export fn ghostty_app_control_act(
        app: *App,
        json: [*]const u8,
        len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        app.core_app.controlAct(json[0..len]) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// One page of the control room's right side, as JSON: the answer to
    /// `req`, one JSON request -- the performance page's and the task
    /// page's (task 2015, `polter-artifacts/2015/API.md` §2). Same buffer
    /// rule as `ghostty_app_control_snapshot`; a second call with the same
    /// request hands back the same answer, so a host may ask for the length
    /// first.
    ///
    /// Zero is "no answer yet": a host draws nothing then.
    export fn ghostty_app_control_page(
        app: *App,
        req: [*]const u8,
        len: usize,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const room = if (buf != null) cap else 0;
        return copyJsonOut(app.core_app.controlPage(req[0..len], room), buf, cap);
    }

    // App-thread-only native consent. An older core has no trusted request.
    export fn ghostty_app_web_debugger_pending(app: *App, buf: ?[*]u8, cap: usize) usize {
        if (comptime @hasDecl(CoreApp, "webDebuggerPending") and
            @hasDecl(CoreApp, "webDebuggerStatus") and
            @hasDecl(CoreApp, "webDebuggerConfirm") and
            @hasDecl(CoreApp, "webDebuggerRevoke"))
        {
            var arena = std.heap.ArenaAllocator.init(app.core_app.alloc);
            defer arena.deinit();
            const alloc = arena.allocator();
            const pending = (app.core_app.webDebuggerPending(alloc) catch return 0) orelse return 0;
            return copyWebDebuggerPending(alloc, pending, buf, cap);
        }
        return 0;
    }

    fn copyWebDebuggerPending(alloc: std.mem.Allocator, pending: anytype, buf: ?[*]u8, cap: usize) usize {
        const Candidate = struct {
            candidate_id: u64,
            task: u64,
            seat: []const u8,
            terminal: u64,
            session_generation: u64,
            dispatch_generation: u64,
        };
        const candidates = alloc.alloc(Candidate, pending.candidates.len) catch return 0;
        for (candidates, pending.candidates) |*dest, src| dest.* = .{
            .candidate_id = src.candidate_id,
            .task = src.task,
            .seat = src.seat,
            .terminal = src.terminal,
            .session_generation = src.session_generation,
            .dispatch_generation = src.dispatch_generation,
        };
        const json = std.json.Stringify.valueAlloc(alloc, .{
            .request_id = pending.request_id,
            .candidates = candidates,
            .scope = pending.scope,
        }, .{}) catch return 0;
        if (buf != null and cap <= json.len) return 0;
        return copyJsonOut(json, buf, cap);
    }

    fn browserDebuggerPending(app: *App, buf: ?[*]u8, cap: usize, attach: bool) usize {
        if (comptime !@hasDecl(CoreApp, "browserDebuggerPending")) return 0;
        var arena = std.heap.ArenaAllocator.init(app.core_app.alloc);
        defer arena.deinit();
        const alloc = arena.allocator();
        const pending = (app.core_app.browserDebuggerPending(if (attach) .attach else .dom, alloc) catch return 0) orelse return 0;
        return copyWebDebuggerPending(alloc, pending, buf, cap);
    }

    export fn ghostty_app_dom_debugger_pending(app: *App, buf: ?[*]u8, cap: usize) usize {
        return browserDebuggerPending(app, buf, cap, false);
    }

    export fn ghostty_app_dom_debugger_status(app: *App, request: u64) u32 {
        if (comptime !@hasDecl(CoreApp, "browserDebuggerStatus")) return 0;
        return app.core_app.browserDebuggerStatus(.dom, request);
    }

    export fn ghostty_app_dom_debugger_confirm(app: *App, request: u64, candidate: u64) bool {
        if (comptime !@hasDecl(CoreApp, "browserDebuggerConfirm")) return false;
        return app.core_app.browserDebuggerConfirm(.dom, request, candidate);
    }

    export fn ghostty_app_dom_debugger_revoke(app: *App, request: u64) bool {
        if (comptime !@hasDecl(CoreApp, "browserDebuggerRevoke")) return false;
        return app.core_app.browserDebuggerRevoke(.dom, request);
    }

    export fn ghostty_app_attach_debugger_pending(app: *App, buf: ?[*]u8, cap: usize) usize {
        return browserDebuggerPending(app, buf, cap, true);
    }

    export fn ghostty_app_attach_debugger_status(app: *App, request: u64) u32 {
        if (comptime !@hasDecl(CoreApp, "browserDebuggerStatus")) return 0;
        return app.core_app.browserDebuggerStatus(.attach, request);
    }

    export fn ghostty_app_attach_debugger_confirm(app: *App, request: u64, candidate: u64) bool {
        if (comptime !@hasDecl(CoreApp, "browserDebuggerConfirm")) return false;
        return app.core_app.browserDebuggerConfirm(.attach, request, candidate);
    }

    export fn ghostty_app_attach_debugger_revoke(app: *App, request: u64) bool {
        if (comptime !@hasDecl(CoreApp, "browserDebuggerRevoke")) return false;
        return app.core_app.browserDebuggerRevoke(.attach, request);
    }

    export fn ghostty_app_web_host_offer(app: *App, role: ?*u32) u64 {
        const out = role orelse return 0;
        out.* = 0;
        if (comptime !@hasDecl(CoreApp, "webHostOffer")) return 0;
        return app.core_app.webHostOffer(out);
    }

    export fn ghostty_app_web_host_choose(app: *App, request: u64, accept: bool) bool {
        if (comptime !@hasDecl(CoreApp, "webHostChoose")) return false;
        return app.core_app.webHostChoose(request, accept);
    }

    export fn ghostty_web_host_agent_plist_name() ?[*:0]const u8 {
        if (comptime !@hasDecl(CoreApp, "webHostAgentPlistName")) return null;
        return CoreApp.webHostAgentPlistName();
    }

    export fn ghostty_app_web_host_service_enabled(app: *App, enabled: bool) void {
        if (comptime @hasDecl(CoreApp, "webHostServiceEnabled")) app.core_app.webHostServiceEnabled(enabled);
    }

    export fn ghostty_app_web_host_service_stopped(app: *App) bool {
        if (comptime !@hasDecl(CoreApp, "webHostServiceStopped")) return true;
        return app.core_app.webHostServiceStopped();
    }

    export fn ghostty_app_web_debugger_status(app: *App, request_id: u64) u32 {
        if (comptime @hasDecl(CoreApp, "webDebuggerStatus")) {
            return switch (app.core_app.webDebuggerStatus(request_id)) {
                .invalid => 0,
                .pending => 1,
                .awaiting_redeem => 2,
                .active => 3,
            };
        }
        return 0;
    }

    export fn ghostty_app_web_debugger_confirm(app: *App, request_id: u64, candidate_id: u64) bool {
        if (comptime @hasDecl(CoreApp, "webDebuggerConfirm")) {
            return app.core_app.webDebuggerConfirm(request_id, candidate_id);
        }
        return false;
    }

    export fn ghostty_app_web_debugger_revoke(app: *App, request_id: u64) bool {
        if (comptime @hasDecl(CoreApp, "webDebuggerRevoke")) {
            return app.core_app.webDebuggerRevoke(request_id);
        }
        return false;
    }

    /// **The size probe is not a second execution** (task 3493). The one
    /// slot and the decision live in `poltergeist.files.Door`; a probe runs
    /// `filesExecute` once, and the matching buffer call copies the cached
    /// answer. The host is synchronous on the app thread, so no other
    /// request can arrive between the two calls.
    threadlocal var files_probe: poltergeistpkg.files.Door.Probe = .{};

    const FilesCtx = struct {
        core: *CoreApp,
        arena: Allocator,
    };

    fn filesExecute(ctx: *FilesCtx, request: []const u8) Allocator.Error![]const u8 {
        const answer = try ctx.core.filesAnswer(ctx.arena, request);
        return answer orelse "";
    }

    /// The five `files_*` requests, for a **host** (task 2628, #2140 M1/W1;
    /// `src/poltergeist/files/Tickets.zig`). `req` is one JSON request --
    /// the same text the socket carries -- and the answer is the same JSON
    /// the socket would have carried, by the persona buffer rule: the real
    /// length back, one NUL after it when it fits, and the same answer on a
    /// second call with the same request so a host may ask for the size
    /// first.
    ///
    /// **Zero bytes for a request that is not one of the six.** A host
    /// that asks for something else is told nothing rather than answered
    /// with somebody else's shape.
    ///
    /// ⚠️ **Not an agent's door and not a plugin's.** These are refused to
    /// both, on purpose, everywhere else (`src/poltergeist/rpc.zig`); here
    /// the caller has no terminal id at all, and what makes the door safe
    /// is the ticket: a token the core minted for one workdir and one scope,
    /// against which `Tickets.resolve` judges every path on every call.
    /// App thread only.
    export fn ghostty_app_files(
        app: *App,
        req: [*]const u8,
        len: usize,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const core = app.core_app;
        var arena: std.heap.ArenaAllocator = .init(core.alloc);
        defer arena.deinit();
        var ctx: FilesCtx = .{ .core = core, .arena = arena.allocator() };
        return poltergeistpkg.files.Door.door(
            @intFromPtr(app),
            &files_probe,
            req[0..len],
            buf,
            cap,
            filesExecute,
            &ctx,
        ) catch blk: {
            // **A failed probe must not hand back a length**: the host would
            // allocate and call again, and a side-effecting request would run
            // twice. Zero is this door's "no answer", so the host stops.
            if (buf == null) break :blk 0;
            break :blk copyJsonOut(files_fallback, buf, cap);
        };
    }

    /// What a files request that could not be answered at all says. Named
    /// rather than empty, because "out of memory" and "that is not one of
    /// the six" are different things and a host reads neither as a file.
    const files_fallback =
        \\{"refused":"unavailable","why":"the core could not answer"}
    ;

    /// A chat tab's **read**, as JSON (task 2778, slice 3). `req` is one
    /// JSON request in the shape the socket carries
    /// (`{"method":"group_read",…}`), and the answer is JSON by the
    /// files buffer rule: the real length back, one NUL after it when it
    /// fits, and the same answer on a second call with the same request --
    /// **so asking the size first is safe here, because a read changes
    /// nothing.**
    ///
    /// **Not a surface.** A person's chat is not a property of a terminal:
    /// there may be no supervisor and no terminal in sight, and a door that
    /// named one would make the window's own chat depend on one that may not
    /// exist. Same shape as `ghostty_app_files` above, for the same reason.
    ///
    /// **Only named methods**: `group_read`, the three bounded history
    /// calls `chat_history_begin`, `chat_history_poll` and
    /// `chat_history_cancel` (including around/context/reference), the three
    /// `chat_search_*` calls, and `chat_metadata` (task 2793).
    /// Anything else is
    /// refused rather than served: this is a chat tab's door, not a second
    /// way for a host to call every tool an agent has. That is
    /// `App.chatReadAnswer`'s rule, where each accepted method is named.
    ///
    /// **Who is asking is the person at the keyboard**: an agent has no C
    /// ABI, so reaching this at all is being the host, and the request
    /// carries no caller field to claim otherwise (the rule
    /// `ghostty_app_control_act` states). App thread only.
    export fn ghostty_app_chat_read(
        app: *App,
        req: [*]const u8,
        len: usize,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const core = app.core_app;
        var arena: std.heap.ArenaAllocator = .init(core.alloc);
        defer arena.deinit();
        const answer = core.chatReadAnswerForBuffer(arena.allocator(), req[0..len], if (buf != null) cap else 0) catch
            return copyJsonOut(chat_fallback, buf, cap);
        return copyJsonOut(answer, buf, cap);
    }

    /// What a chat request that could not be answered at all says. Named
    /// rather than empty, as `files_fallback` is: a host reads neither as a
    /// conversation.
    const chat_fallback =
        \\{"error":"unavailable"}
    ;

    /// The group a click on a notification raised from terminal `id` (a
    /// `ghostty_surface_poltergeist_id`) opens the control room at: the
    /// group it supervises, else the first it is in, in the control room's
    /// order (`ControlRoom.groupToShow`, task 1538). Same buffer rule as
    /// `ghostty_surface_persona_face`. **Zero means it is in no group**, and
    /// the click goes to its own tab and pane. Asked when the notification
    /// is raised, not when it is clicked: it is about who it was then.
    export fn ghostty_app_notification_group(
        app: *App,
        id: u64,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        return copyJsonOut(app.core_app.notificationGroup(id) orelse "", buf, cap);
    }

    /// The host's word on its control room, for the notifications
    /// (`ControlNotify.Sight`): `{"in_front":bool,"cards":["group",…]}`.
    /// False with the error's name when it could not be read; the last
    /// report then stands.
    export fn ghostty_app_control_presence(
        app: *App,
        json: [*]const u8,
        len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        app.core_app.controlPresence(json[0..len]) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// Write `json` into the caller's buffer by the persona buffer rule:
    /// the real length back, one NUL after it when it fits.
    fn copyJsonOut(json: []const u8, buf: ?[*]u8, cap: usize) usize {
        return poltergeistpkg.files.Door.copyJsonOut(json, buf, cap);
    }

    /// Say why a call failed: the error's name, NUL-terminated, cut to fit.
    /// A name rather than a sentence because the sentence is the
    /// interface's to write, in the user's language.
    fn copyErrorOut(err: anyerror, buf: ?[*]u8, cap: usize) void {
        const b = buf orelse return;
        if (cap == 0) return;
        const name = @errorName(err);
        const n = @min(name.len, cap - 1);
        @memcpy(b[0..n], name[0..n]);
        b[n] = 0;
    }

    /// What a render that threw answers with. An error named as one, not an
    /// empty library: "you have no roles" is a sentence the window already
    /// has, and it would be a lie here.
    const catalog_fallback =
        \\{"loaded":false,"error":"the role library could not be rendered","path":null,"personas":[]}
    ;
    const clis_fallback =
        \\{"stale":true,"refreshing":false,"clis":[]}
    ;
    /// `skills` null, as it is whenever what ships is not known.
    const skills_fallback =
        \\{"error":"the official skills could not be rendered","skills":null}
    ;

    /// Every role in the library, as JSON: `PersonaStore.writeCatalogJson`,
    /// the same document `role_list` answers with. Same buffer rule as
    /// `ghostty_surface_persona_face`.
    export fn ghostty_app_persona_catalog(
        app: *App,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const core = app.core_app;
        const json = core.personaCatalogJson(core.alloc) catch
            return copyJsonOut(catalog_fallback, buf, cap);
        defer core.alloc.free(json);
        return copyJsonOut(json, buf, cap);
    }

    /// Add or replace one role (`json` is one persona object). False, with
    /// the reason's name in `err`, when it was not written; nothing about
    /// the library changes then.
    export fn ghostty_app_persona_put(
        app: *App,
        json: [*]const u8,
        len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        // The library window: the user, who may set anything in a role.
        app.core_app.putPersona(json[0..len], .user) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// Every squad template, as JSON (`SquadStore.writeCatalogJson`). Same
    /// buffer rule as `ghostty_app_persona_catalog`. The host binding is
    /// slice S6; nothing calls this yet.
    export fn ghostty_app_squad_catalog(
        app: *App,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const core = app.core_app;
        const json = core.squadCatalogJson(core.alloc) catch
            return copyJsonOut(squad_catalog_fallback, buf, cap);
        defer core.alloc.free(json);
        return copyJsonOut(json, buf, cap);
    }

    const squad_catalog_fallback =
        \\{"loaded":false,"error":"the squad templates could not be rendered","squads":[]}
    ;

    /// Add or replace one template (`json` is one squad object). The
    /// library window: the user, who may make any. False, with the
    /// reason's name in `err`, when it was not written.
    export fn ghostty_app_squad_put(
        app: *App,
        json: [*]const u8,
        len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        app.core_app.putSquad(json[0..len], .user) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    export fn ghostty_app_squad_delete(
        app: *App,
        key: [*]const u8,
        len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        app.core_app.deleteSquad(key[0..len], .user) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// The Agent CLI page (task 2156): `App.settingsLaunchersJson`, values
    /// and all -- for the settings form, which is the one place they are
    /// shown. Same buffer rule as `ghostty_app_persona_catalog`.
    export fn ghostty_app_launchers(app: *App, buf: ?[*]u8, cap: usize) usize {
        const core = app.core_app;
        const json = core.settingsLaunchersJson(core.alloc) catch
            return copyJsonOut("{\"presets\":[],\"roles\":[],\"file\":{\"launchers\":[]}}", buf, cap);
        defer core.alloc.free(json);
        return copyJsonOut(json, buf, cap);
    }

    /// Add or replace one Agent CLI of the person's own, its role switches
    /// as given. False, with the reason's name in `err`, when it was not
    /// written; nothing changes then.
    export fn ghostty_app_launcher_put(app: *App, json: [*]const u8, len: usize, err: ?[*]u8, cap: usize) bool {
        app.core_app.settingsPutLauncher(json[0..len]) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    export fn ghostty_app_launcher_delete(app: *App, key: [*]const u8, len: usize, err: ?[*]u8, cap: usize) bool {
        app.core_app.settingsDeleteLauncher(key[0..len]) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// The role library ticking or unticking an Agent CLI of the person's
    /// own for a role (task 2156 v3).
    export fn ghostty_app_role_launcher_set(app: *App, role: [*]const u8, role_len: usize, key: [*]const u8, key_len: usize, on: bool, err: ?[*]u8, cap: usize) bool {
        app.core_app.settingsRoleLauncherSet(role[0..role_len], key[0..key_len], on) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    export fn ghostty_app_persona_delete(
        app: *App,
        key: [*]const u8,
        len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        app.core_app.deletePersona(key[0..len]) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// Put an official role back to the one this build ships. With
    /// `everything`, and only when the file of changes cannot be read at
    /// all, that file is moved aside and every official role and skill goes
    /// back; without it that case answers `OverridesUnreadable`, which is
    /// the host's cue to ask the person in those words first.
    ///
    /// This, `_adopt` and the two skill calls below exist on this surface
    /// alone. There is no MCP tool for any of them: what an official role
    /// or skill says is what binds the agent reading it.
    export fn ghostty_app_persona_restore(
        app: *App,
        key: [*]const u8,
        len: usize,
        everything: bool,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        app.core_app.restorePersona(key[0..len], everything) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// "I know, keep mine": an official role in state `modified_stale`
    /// goes back to `modified`, with what the person changed untouched.
    export fn ghostty_app_persona_acknowledge(
        app: *App,
        key: [*]const u8,
        len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        app.core_app.acknowledgePersona(key[0..len]) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// Keep a role the library file holds under an official key (the
    /// catalog's `shadowed`) as the person's own, under a new key.
    export fn ghostty_app_persona_adopt(
        app: *App,
        key: [*]const u8,
        len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        app.core_app.adoptPersona(key[0..len]) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// Every skill Polter ships, as JSON: its text in use, the shipped
    /// text, and where the two stand (`skill_store.writeCatalogJson`).
    export fn ghostty_app_official_skills(
        app: *App,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const core = app.core_app;
        const json = core.officialSkillsJson(core.alloc) catch
            return copyJsonOut(skills_fallback, buf, cap);
        defer core.alloc.free(json);
        return copyJsonOut(json, buf, cap);
    }

    /// Save the person's copy of a shipped skill (`text` is the whole
    /// file, frontmatter included).
    export fn ghostty_app_official_skill_put(
        app: *App,
        name: [*]const u8,
        name_len: usize,
        text: [*]const u8,
        text_len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        app.core_app.putOfficialSkill(name[0..name_len], text[0..text_len]) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// "Keep mine" for a shipped skill whose state is `modified_stale` (or
    /// `unknown` because the copy has no record): it goes to `modified`.
    export fn ghostty_app_official_skill_acknowledge(
        app: *App,
        name: [*]const u8,
        len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        app.core_app.acknowledgeOfficialSkill(name[0..len]) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// Put a shipped skill back to the shipped text.
    export fn ghostty_app_official_skill_restore(
        app: *App,
        name: [*]const u8,
        len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        app.core_app.restoreOfficialSkill(name[0..len]) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// What each agent CLI here offers, as JSON (`agent_cli.Cache`). A copy
    /// of a cache: this never runs anything on the calling thread. With
    /// `refresh`, a new read starts on its own thread first, and the answer
    /// says `refreshing` until it lands.
    export fn ghostty_app_agent_clis(
        app: *App,
        refresh: bool,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const core = app.core_app;
        const json = core.agentClisJson(core.alloc, refresh) catch
            return copyJsonOut(clis_fallback, buf, cap);
        defer core.alloc.free(json);
        return copyJsonOut(json, buf, cap);
    }

    const plugins_fallback =
        \\{"ok":false,"error":"the plugin list could not be rendered","plugins":[]}
    ;

    /// Every plugin, as JSON: the document `plugin_list` answers with
    /// (`App.pluginListJson`), so the settings window and an agent read the
    /// same state, failures and note. Same buffer rule as
    /// `ghostty_app_persona_catalog`.
    export fn ghostty_app_plugin_list(
        app: *App,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const core = app.core_app;
        const json = core.pluginListJson(core.alloc) catch
            return copyJsonOut(plugins_fallback, buf, cap);
        defer core.alloc.free(json);
        return copyJsonOut(json, buf, cap);
    }

    /// Test one plugin the way `plugin_test` does. True with the report in
    /// `out`; false with the error's name there (`TooSoon`, `NoSuchPlugin`,
    /// ...). **Called once, not asked for a size first**: a test sends a
    /// real notification, so the report is cut to fit `out` (on a UTF-8
    /// boundary) rather than produced twice.
    export fn ghostty_app_plugin_test(
        app: *App,
        key: [*]const u8,
        len: usize,
        out: ?[*]u8,
        cap: usize,
    ) bool {
        const core = app.core_app;
        const said = core.testPlugin(core.alloc, key[0..len]) catch |e| {
            copyErrorOut(e, out, cap);
            return false;
        };
        defer core.alloc.free(said);
        TextOut.copy(said, out, cap);
        return true;
    }

    /// Save one plugin's settings from the settings window, through the
    /// same writer `plugin_configure` uses (`App.configurePlugin`, as the
    /// user). `json` is `{"enabled": bool, "params": {"name": "value"}}`.
    /// True with how its resident copy stands in `out` -- `already_running`
    /// means the new settings wait for a restart; false with the error's
    /// name there. Called once: it writes.
    export fn ghostty_app_plugin_configure(
        app: *App,
        key: [*]const u8,
        key_len: usize,
        json: [*]const u8,
        json_len: usize,
        out: ?[*]u8,
        cap: usize,
    ) bool {
        const core = app.core_app;
        const started = core.configurePluginJson(
            core.alloc,
            key[0..key_len],
            json[0..json_len],
        ) catch |e| {
            copyErrorOut(e, out, cap);
            return false;
        };
        TextOut.copy(@tagName(started), out, cap);
        return true;
    }

    const config_form_fallback =
        \\{"error":"the settings table could not be rendered","main":null,"backup":null,"errors":[],"sections":[],"items":[]}
    ;
    const config_set_fallback =
        \\{"ok":false,"key":null,"code":"failed","message":"the result could not be rendered","source":null}
    ;

    /// The settings window's General section: every config key with its
    /// group, control, value and source (`configpkg.form.formJson`). Loads
    /// the config from disk the way this app's config was loaded
    /// (`Config._origin`: the host's own file under `GHOSTTY_CONFIG_PATH`,
    /// else the default files), so it answers for the files as they are
    /// now, not for the config this app last applied.
    /// Settings > General > Log Management: the page's JSON
    /// (`Storage.writeUsage`). Call with no buffer for the size first, as
    /// `ghostty_app_config_form`; each call reads the disk again. Zero when
    /// there is no state directory yet.
    export fn ghostty_app_storage_usage(
        app: *App,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const alloc = app.core_app.alloc;
        const json = app.core_app.storageUsageJson(alloc) catch |err| {
            log.warn("storage usage: could not render: {t}", .{err});
            return 0;
        };
        defer alloc.free(json);
        return copyJsonOut(json, buf, cap);
    }

    /// "Clear…" on one row, by its key (`Storage.Kind`). **Does it once,
    /// whatever `buf` is** -- unlike the readers above it is not to be
    /// called twice for its size: pass a buffer of a few hundred bytes. It
    /// answers `{"ok":true,"files":N,"bytes":N}`, or `{"ok":false,"error":
    /// "<name>"}` (`UnknownKind`, `ProjectUnreadable`, `LogsClosed`, …).
    export fn ghostty_app_storage_clear(
        app: *App,
        key_ptr: [*]const u8,
        key_len: usize,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        var out: [256]u8 = undefined;
        const kind = std.meta.stringToEnum(poltergeistpkg.Storage.Kind, key_ptr[0..key_len]) orelse
            return copyJsonOut("{\"ok\":false,\"error\":\"UnknownKind\"}", buf, cap);
        const r = app.core_app.storageClear(kind) catch |err| {
            const text = std.fmt.bufPrint(&out, "{{\"ok\":false,\"error\":\"{t}\"}}", .{err}) catch return 0;
            return copyJsonOut(text, buf, cap);
        };
        const text = std.fmt.bufPrint(&out, "{{\"ok\":true,\"files\":{d},\"bytes\":{d}}}", .{ r.files + r.dirs, r.bytes }) catch return 0;
        return copyJsonOut(text, buf, cap);
    }

    export fn ghostty_app_config_form(
        app: *App,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const alloc = app.core_app.alloc;
        const json = configpkg.form.formJson(alloc, app.config._origin) catch |err| {
            log.warn("config form: could not render: {t}", .{err});
            return copyJsonOut(config_form_fallback, buf, cap);
        };
        defer alloc.free(json);
        return copyJsonOut(json, buf, cap);
    }

    /// The settings search (`configpkg.form.searchJson`): which of the
    /// entries the host describes match the query, best first.
    export fn ghostty_app_config_form_search(
        app: *App,
        entries: [*]const u8,
        entries_len: usize,
        query: [*]const u8,
        query_len: usize,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const alloc = app.core_app.alloc;
        const json = configpkg.form.searchJson(alloc, entries[0..entries_len], query[0..query_len]) catch |err| {
            log.warn("config form: search failed: {t}", .{err});
            return copyJsonOut("{\"hits\":[]}", buf, cap);
        };
        defer alloc.free(json);
        return copyJsonOut(json, buf, cap);
    }

    /// Write one key into the main config file; `value` null restores the
    /// default. The write happens once per call, so a result that did not
    /// fit is read back with `ghostty_app_config_set_result`, not by
    /// calling this again. Reloading is the host's, as for any edit.
    export fn ghostty_app_config_set(
        app: *App,
        key: [*]const u8,
        key_len: usize,
        value: ?[*]const u8,
        value_len: usize,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        const alloc = app.core_app.alloc;
        const v: ?[]const u8 = if (value) |p| p[0..value_len] else null;
        const json = configpkg.form.setJson(alloc, &configpkg.form.state, app.config._origin, key[0..key_len], v) catch
            return copyJsonOut(config_set_fallback, buf, cap);
        defer alloc.free(json);
        return copyJsonOut(json, buf, cap);
    }

    /// The last `ghostty_app_config_set` result again, without writing.
    export fn ghostty_app_config_set_result(
        app: *App,
        buf: ?[*]u8,
        cap: usize,
    ) usize {
        _ = app;
        const last = configpkg.form.state.last_result orelse
            return copyJsonOut(config_set_fallback, buf, cap);
        return copyJsonOut(last, buf, cap);
    }

    /// Open a tab beside this terminal and start a CLI in it wearing a role
    /// -- what "Launch with Role" does, and the same path `role_launch`
    /// takes. `cli` may be empty for a role set up for exactly one. The new
    /// tab starts where this one is standing.
    export fn ghostty_surface_persona_launch(
        surface: *Surface,
        key: [*]const u8,
        key_len: usize,
        cli: [*]const u8,
        cli_len: usize,
        err: ?[*]u8,
        cap: usize,
    ) bool {
        const core = surface.core_surface.app;
        var arena: std.heap.ArenaAllocator = .init(core.alloc);
        defer arena.deinit();
        _ = core.launchPersona(
            arena.allocator(),
            surface.core_surface.id,
            key[0..key_len],
            cli[0..cli_len],
            "",
            // The library window's Launch button: a tab, as it always was.
            .tab,
            null,
            null,
            // A person's click: no supervisor's group to join.
            null,
        ) catch |e| {
            copyErrorOut(e, err, cap);
            return false;
        };
        return true;
    }

    /// The application is quitting (task 2086): every terminal writes down
    /// its last screenful and scrollback, which `ghostty_app_free` would
    /// have had them do and which no host calls as it quits. Waits a second
    /// at most.
    ///
    /// The child processes the core started are ended in the same call
    /// (task 3237): the resident plugins get end of input first and are
    /// killed only if they do not take it, and the one-shot adapters still
    /// running are killed. Neither host frees the app as it quits, so
    /// `App.deinit` -- the only place that stopped a resident -- never runs;
    /// without this a plugin that ignores end of input simply stayed.
    /// The Windows host has one path that skips this call (a quit inside a
    /// tick); there the Job Objects do the work when the process goes.
    export fn ghostty_app_quitting(v: *App) void {
        v.core_app.writeDownBeforeQuit();
    }

    export fn ghostty_app_cancel_managed_tabs(v: ?*App) void {
        if (!CoreApp.isManagedCliTabThread()) return;
        const app = v orelse return;
        app.core_app.shutdownManagedSeatJobs();
    }

    export fn ghostty_app_free(v: *App) void {
        const core_app = v.core_app;
        v.terminate();
        global.alloc().destroy(v);
        core_app.destroy();
    }

    /// Update the focused state of the app.
    export fn ghostty_app_set_focus(
        app: *App,
        focused: bool,
    ) void {
        app.focusEvent(focused);
    }

    /// Notify the app of a global keypress capture. This will return
    /// true if the key was captured by the app, in which case the caller
    /// should not process the key.
    export fn ghostty_app_key(
        app: *App,
        event: KeyEvent,
    ) bool {
        return app.keyEvent(.app, event.keyEvent()) catch |err| {
            log.warn("error processing key event err={}", .{err});
            return false;
        };
    }

    /// Returns true if the given key event would trigger a binding
    /// if it were sent to the surface right now. The "right now"
    /// is important because things like trigger sequences are only
    /// valid until the next key event.
    export fn ghostty_config_key_is_binding(
        config: *Config,
        event: KeyEvent,
    ) bool {
        const core_event = event.keyEvent().core() orelse {
            log.warn("error processing key event", .{});
            return false;
        };

        return config.keyEventIsBinding(core_event);
    }

    /// Notify the app that the keyboard was changed. This causes the
    /// keyboard layout to be reloaded from the OS.
    export fn ghostty_app_keyboard_changed(v: *App) void {
        v.reloadKeymap() catch |err| {
            log.err("error reloading keyboard map err={}", .{err});
            return;
        };
    }

    /// Open the configuration.
    export fn ghostty_app_open_config(v: *App) void {
        _ = v.performAction(.app, .open_config, .new_window) catch |err| {
            log.err("error reloading config err={}", .{err});
            return;
        };
    }

    /// Update the configuration to the provided config. This will propagate
    /// to all surfaces as well.
    export fn ghostty_app_update_config(
        v: *App,
        config: *const Config,
    ) void {
        v.core_app.updateConfig(v, config) catch |err| {
            log.err("error updating config err={}", .{err});
            return;
        };
    }

    /// Returns true if the app needs to confirm quitting.
    export fn ghostty_app_needs_confirm_quit(v: *App) bool {
        return v.core_app.needsConfirmQuit();
    }

    /// Returns true if the app has global keybinds.
    export fn ghostty_app_has_global_keybinds(v: *App) bool {
        return v.hasGlobalKeybinds();
    }

    /// The answer to a `poltergeist_screenshot` action that said `pending`.
    /// See `ghostty.h`: once per token, on the app thread.
    export fn ghostty_app_poltergeist_screenshot_complete(
        v: *App,
        token: u64,
        result: c_int,
        json: ?[*]const u8,
        len: usize,
    ) void {
        const text: []const u8 = if (json) |p| p[0..len] else "";
        v.core_app.poltergeistScreenshotComplete(token, result, text);
    }

    /// Update the color scheme of the app.
    export fn ghostty_app_set_color_scheme(v: *App, scheme_raw: c_int) void {
        const scheme = std.enums.fromInt(apprt.ColorScheme, scheme_raw) orelse return;

        v.core_app.colorSchemeEvent(v, scheme) catch |err| {
            log.err("error setting color scheme err={}", .{err});
            return;
        };
    }

    /// Returns initial surface options.
    export fn ghostty_surface_config_new() apprt.Surface.Options {
        return .{};
    }

    /// Create a new surface as part of an app.
    export fn ghostty_surface_new(
        app: *App,
        opts: *const apprt.Surface.Options,
    ) ?*Surface {
        app.last_error_len = 0;
        apprt.failure.clearDetail();
        return surface_new_(app, opts) catch |err| {
            log.err("error initializing surface err={}", .{err});
            const text = apprt.failure.describe(&app.last_error_buf, @errorName(err), apprt.failure.detail());
            app.last_error_len = text.len;
            log.err("surface failure, as the apprt will show it: {s}", .{text});
            return null;
        };
    }

    /// macOS native main-thread entry. Never fall back to an ordinary surface.
    export fn ghostty_surface_new_managed_cli(
        app: *App,
        opts: *const apprt.Surface.Options,
        plan_id: u64,
    ) ?*Surface {
        if (!CoreApp.isManagedCliTabThread()) return null;
        app.last_error_len = 0;
        apprt.failure.clearDetail();
        return managedSurfaceNew(app, opts.*, plan_id) catch |err| {
            log.err("error initializing managed surface err={}", .{err});
            const text = apprt.failure.describe(&app.last_error_buf, @errorName(err), apprt.failure.detail());
            app.last_error_len = text.len;
            return null;
        };
    }

    fn managedSurfaceNew(app: *App, opts: apprt.Surface.Options, plan_id: u64) !*Surface {
        const claim = try app.core_app.claimManagedCliTab(plan_id);
        errdefer app.core_app.failManagedCliTab(plan_id);
        if (opts.platform_tag != @intFromEnum(PlatformTag.macos) or opts.context != .tab or
            opts.command != null or opts.initial_input != null or opts.working_directory != null or
            opts.env_var_count != 0 or opts.poltergeist_chat or opts.wait_after_command or
            opts.history_restore != null or opts.scrollback_restore != null)
            return error.ManagedTabInvalidSurfaceOptions;

        const surface = try app.newSurface(opts, claim);
        errdefer app.closeSurface(surface);
        try app.core_app.recordManagedCliTab(plan_id, &surface.core_surface);
        return surface;
    }

    /// Why the last `ghostty_surface_new` on this app returned null, as text
    /// an apprt can put in front of a person: the error's name, then what the
    /// failing code knew (for OpenGL on Windows, the driver that was there and
    /// the version it offered). "" when the last surface did not fail. Valid
    /// until the next `ghostty_surface_new` on the same app.
    export fn ghostty_app_last_error(app: *App) [*:0]const u8 {
        if (app.last_error_len == 0) return "";
        return app.last_error_buf[0..app.last_error_len :0].ptr;
    }

    fn surface_new_(
        app: *App,
        opts: *const apprt.Surface.Options,
    ) !*Surface {
        return try app.newSurface(opts.*, null);
    }

    export fn ghostty_surface_confirm_managed_tab(surface: ?*Surface, plan_id: u64) bool {
        if (!CoreApp.isManagedCliTabThread() or plan_id == 0) return false;
        const live = surface orelse return false;
        return live.app.core_app.confirmManagedCliTab(&live.core_surface, plan_id);
    }

    export fn ghostty_surface_managed_rollback_state(surface: *Surface, plan_id: u64) u8 {
        if (!CoreApp.isManagedCliTabThread()) return 0;
        return surface.core_surface.managed_tab_rollback.state(plan_id);
    }

    export fn ghostty_surface_free(ptr: *Surface) void {
        ptr.app.closeSurface(ptr);
    }

    /// Returns the userdata associated with the surface.
    export fn ghostty_surface_userdata(surface: *Surface) ?*anyopaque {
        return surface.userdata;
    }

    /// Returns the app associated with a surface.
    export fn ghostty_surface_app(surface: *Surface) *App {
        return surface.app;
    }

    /// Returns the config to use for surfaces that inherit from this one.
    export fn ghostty_surface_inherited_config(
        surface: *Surface,
        source: apprt.surface.NewSurfaceContext,
    ) Surface.Options {
        return surface.newSurfaceOptions(source);
    }

    /// Update the configuration to the provided config for only this surface.
    export fn ghostty_surface_update_config(
        surface: *Surface,
        config: *const Config,
    ) void {
        surface.core_surface.updateConfig(config) catch |err| {
            log.err("error updating config err={}", .{err});
            return;
        };
    }

    /// Returns true if the surface needs to confirm quitting.
    export fn ghostty_surface_needs_confirm_quit(surface: *Surface) bool {
        return surface.core_surface.needsConfirmQuit();
    }

    /// Returns true if the surface process has exited.
    export fn ghostty_surface_process_exited(surface: *Surface) bool {
        return surface.core_surface.child_exited;
    }

    /// Returns true if the surface has a selection.
    export fn ghostty_surface_has_selection(surface: *Surface) bool {
        return surface.core_surface.hasSelection();
    }

    /// Same as ghostty_surface_read_text but reads from the user selection,
    /// if any.
    export fn ghostty_surface_read_selection(
        surface: *Surface,
        result: *Text,
    ) bool {
        const core_surface = &surface.core_surface;
        core_surface.renderer_state.mutex.lockUncancelable(global.io());
        defer core_surface.renderer_state.mutex.unlock(global.io());

        // If we don't have a selection, do nothing.
        const core_sel = core_surface.io.terminal.screens.active.selection orelse return false;

        // Read the text from the selection.
        return readTextLocked(surface, core_sel, result);
    }

    /// One message in the chat window.
    /// Read some arbitrary text from the surface.
    ///
    /// This is an expensive operation so it shouldn't be called too
    /// often. We recommend that callers cache the result and throttle
    /// calls to this function.
    export fn ghostty_surface_read_text(
        surface: *Surface,
        sel: Selection,
        result: *Text,
    ) bool {
        surface.core_surface.renderer_state.mutex.lockUncancelable(global.io());
        defer surface.core_surface.renderer_state.mutex.unlock(global.io());

        const core_sel = sel.core(
            surface.core_surface.renderer_state.terminal.screens.active,
        ) orelse return false;

        return readTextLocked(surface, core_sel, result);
    }

    fn readTextLocked(
        surface: *Surface,
        core_sel: terminal.Selection,
        result: *Text,
    ) bool {
        const core_surface = &surface.core_surface;

        // Get our text directly from the core surface.
        const text = core_surface.dumpTextLocked(
            global.alloc(),
            core_sel,
        ) catch |err| {
            log.warn("error reading text err={}", .{err});
            return false;
        };

        const vp: CoreSurface.Text.Viewport = text.viewport orelse .{
            .tl_px_x = -1,
            .tl_px_y = -1,
            .offset_start = 0,
            .offset_len = 0,
        };

        result.* = .{
            .tl_px_x = vp.tl_px_x,
            .tl_px_y = vp.tl_px_y,
            .offset_start = vp.offset_start,
            .offset_len = vp.offset_len,
            .text = text.text.ptr,
            .text_len = text.text.len,
        };

        return true;
    }

    export fn ghostty_surface_free_text(_: *Surface, ptr: *Text) void {
        ptr.deinit();
    }

    /// Tell the surface that it needs to schedule a render
    export fn ghostty_surface_refresh(surface: *Surface) void {
        surface.refresh();
    }

    /// Tell the surface that it needs to schedule a render
    /// call as soon as possible (NOW if possible).
    export fn ghostty_surface_draw(surface: *Surface) void {
        surface.draw();
    }

    /// Update the size of a surface. This will trigger resize notifications
    /// to the pty and the renderer.
    export fn ghostty_surface_set_size(surface: *Surface, w: u32, h: u32) void {
        surface.updateSize(w, h);
    }

    /// Return the size information a surface has.
    export fn ghostty_surface_size(surface: *Surface) SurfaceSize {
        const grid_size = surface.core_surface.size.grid();
        return .{
            .columns = grid_size.columns,
            .rows = grid_size.rows,
            .width_px = surface.core_surface.size.screen.width,
            .height_px = surface.core_surface.size.screen.height,
            .cell_width_px = surface.core_surface.size.cell.width,
            .cell_height_px = surface.core_surface.size.cell.height,
        };
    }

    /// Returns the PID of the foreground process for the surface PTY.
    export fn ghostty_surface_foreground_pid(surface: *Surface) u64 {
        return surface.core_surface.getProcessInfo(.foreground_pid) orelse 0;
    }

    /// Returns the PTY name for the surface. The returned string must be
    /// freed by the caller via ghostty_string_free.
    export fn ghostty_surface_tty_name(surface: *Surface) String {
        const tty_name = surface.core_surface.getProcessInfo(.tty_name) orelse return .empty;
        const copy = surface.app.core_app.alloc.dupeZ(u8, tty_name) catch |err| {
            log.err("error allocating tty name err={}", .{err});
            return .empty;
        };

        return .fromSlice(copy);
    }

    /// Update the color scheme of the surface.
    export fn ghostty_surface_set_color_scheme(surface: *Surface, scheme_raw: c_int) void {
        const scheme = std.enums.fromInt(apprt.ColorScheme, scheme_raw) orelse return;
        surface.colorSchemeCallback(scheme);
    }

    /// Update the content scale of the surface.
    export fn ghostty_surface_set_content_scale(surface: *Surface, x: f64, y: f64) void {
        surface.updateContentScale(x, y);
    }

    /// Save the surface's scrollback to `path` (absolute, UTF-8) for a
    /// project. Returns once the request is queued, true if it was; the
    /// file is written on the IO thread, atomically, some time later.
    export fn ghostty_surface_capture_scrollback(
        surface: *Surface,
        path: ?[*:0]const u8,
    ) bool {
        const p = std.mem.sliceTo(path orelse return false, 0);
        // Relative would mean relative to whatever the IO thread's working
        // directory is, which nobody calling this knows.
        if (!std.fs.path.isAbsolute(p)) {
            log.warn("capture_scrollback needs an absolute path path={s}", .{p});
            return false;
        }
        surface.core_surface.captureScrollback(p) catch |err| {
            log.warn("capture_scrollback could not be queued err={}", .{err});
            return false;
        };
        return true;
    }

    /// Keep the surface's scrollback journaled at `path` (absolute, UTF-8,
    /// ending in `.snap`), or stop with null. See `ghostty.h` for what the
    /// return value does and does not mean.
    export fn ghostty_surface_set_scrollback_journal(
        surface: *Surface,
        path: ?[*:0]const u8,
    ) bool {
        const p: ?[]const u8 = if (path) |c| std.mem.sliceTo(c, 0) else null;
        if (p) |v| {
            // Core rewrites and deletes this file, so it only takes a path
            // that looks like a snapshot -- the rule `scrollback.deleteFile`
            // keeps.
            if (!std.fs.path.isAbsolute(v) or !std.mem.endsWith(u8, v, ".snap")) {
                log.warn("set_scrollback_journal needs an absolute path ending in .snap path={s}", .{v});
                return false;
            }
        }
        surface.core_surface.setScrollbackJournal(p) catch |err| {
            log.warn("set_scrollback_journal could not be queued err={}", .{err});
            return false;
        };
        return true;
    }

    /// Update the focused state of a surface.
    export fn ghostty_surface_set_focus(surface: *Surface, focused: bool) void {
        surface.focusCallback(focused);
    }

    /// Update the occlusion state of a surface.
    export fn ghostty_surface_set_occlusion(surface: *Surface, visible: bool) void {
        surface.occlusionCallback(visible);
    }

    /// Filter the mods if necessary. This handles settings such as
    /// `macos-option-as-alt`. The filtered mods should be used for
    /// key translation but should NOT be sent back via the `_key`
    /// function -- the original mods should be used for that.
    export fn ghostty_surface_key_translation_mods(
        surface: *Surface,
        mods_raw: c_int,
    ) c_int {
        const mods: input.Mods = @bitCast(@as(
            input.Mods.Backing,
            @truncate(@as(c_uint, @bitCast(mods_raw))),
        ));
        const result = mods.translation(
            surface.core_surface.config.macos_option_as_alt orelse
                surface.app.keyboardLayout().detectOptionAsAlt(),
        );
        return @intCast(@as(input.Mods.Backing, @bitCast(result)));
    }

    /// Send this for raw keypresses (i.e. the keyDown event on macOS).
    /// This will handle the keymap translation and send the appropriate
    /// key and char events.
    export fn ghostty_surface_key(
        surface: *Surface,
        event: KeyEvent,
    ) bool {
        return surface.app.keyEvent(
            .{ .surface = surface },
            event.keyEvent(),
        ) catch |err| {
            log.warn("error processing key event err={}", .{err});
            return false;
        };
    }

    /// Returns true if the given key event would trigger a binding
    /// if it were sent to the surface right now. The "right now"
    /// is important because things like trigger sequences are only
    /// valid until the next key event.
    export fn ghostty_surface_key_is_binding(
        surface: *Surface,
        event: KeyEvent,
        c_flags: ?*input.Binding.Flags.C,
    ) bool {
        const core_event = event.keyEvent().core() orelse {
            log.warn("error processing key event", .{});
            return false;
        };

        const flags = surface.core_surface.keyEventIsBinding(
            core_event,
        ) orelse return false;
        if (c_flags) |ptr| ptr.* = flags.cval();
        return true;
    }

    /// Send raw text to the terminal. This is treated like a paste
    /// so this isn't useful for sending escape sequences. For that,
    /// individual key input should be used.
    export fn ghostty_surface_text(
        surface: *Surface,
        ptr: [*]const u8,
        len: usize,
    ) void {
        surface.textCallback(ptr[0..len]);
    }

    /// Set the preedit text for the surface. This is used for IME
    /// composition. If the length is 0, then the preedit text is cleared.
    export fn ghostty_surface_preedit(
        surface: *Surface,
        ptr: [*]const u8,
        len: usize,
    ) void {
        surface.preeditCallback(if (len == 0) null else ptr[0..len]);
    }

    /// Returns true if the surface currently has mouse capturing
    /// enabled.
    export fn ghostty_surface_mouse_captured(surface: *Surface) bool {
        return surface.core_surface.mouseCaptured();
    }

    /// Tell the surface that it needs to schedule a render
    export fn ghostty_surface_mouse_button(
        surface: *Surface,
        action: input.MouseButtonState,
        button: input.MouseButton,
        mods: c_int,
    ) bool {
        return surface.mouseButtonCallback(
            action,
            button,
            @bitCast(@as(
                input.Mods.Backing,
                @truncate(@as(c_uint, @bitCast(mods))),
            )),
        );
    }

    /// Update the mouse position within the view.
    export fn ghostty_surface_mouse_pos(
        surface: *Surface,
        x: f64,
        y: f64,
        mods: c_int,
    ) void {
        surface.cursorPosCallback(
            x,
            y,
            @bitCast(@as(
                input.Mods.Backing,
                @truncate(@as(c_uint, @bitCast(mods))),
            )),
        );
    }

    export fn ghostty_surface_mouse_scroll(
        surface: *Surface,
        x: f64,
        y: f64,
        scroll_mods: c_int,
    ) void {
        surface.scrollCallback(
            x,
            y,
            @bitCast(@as(u8, @truncate(@as(c_uint, @bitCast(scroll_mods))))),
        );
    }

    export fn ghostty_surface_mouse_pressure(
        surface: *Surface,
        stage_raw: u32,
        pressure: f64,
    ) void {
        const stage = std.enums.fromInt(input.MousePressureStage, stage_raw) orelse return;
        surface.mousePressureCallback(stage, pressure);
    }

    export fn ghostty_surface_ime_point(
        surface: *Surface,
        x: *f64,
        y: *f64,
        width: *f64,
        height: *f64,
    ) void {
        const pos = surface.core_surface.imePoint();
        x.* = pos.x;
        y.* = pos.y;
        width.* = pos.width;
        height.* = pos.height;
    }

    /// Request that the surface become closed. This will go through the
    /// normal trigger process that a close surface input binding would.
    export fn ghostty_surface_request_close(ptr: *Surface) void {
        // Prefer the binding path so close goes through the same Surface
        // hook as a close-surface keybind, rather than a raw close() that
        // bypasses it.
        const handled = ptr.core_surface.performBindingAction(.{ .close_surface = {} }) catch |err| {
            log.err("error requesting close err={}", .{err});
            return;
        };
        if (!handled) ptr.core_surface.close();
    }

    /// Request that the surface split in the given direction.
    export fn ghostty_surface_split(ptr: *Surface, direction: apprt.action.SplitDirection) void {
        // Menu shortcuts call this C API directly. Route through
        // performBindingAction so menus and keybinds share one path,
        // matching GTK.
        const action: input.Binding.Action = .{
            .new_split = switch (direction) {
                .right => .right,
                .left => .left,
                .down => .down,
                .up => .up,
            },
        };
        _ = ptr.core_surface.performBindingAction(action) catch |err| {
            log.err("error creating new split err={}", .{err});
            return;
        };
    }

    /// Focus on the next split (if any).
    export fn ghostty_surface_split_focus(
        ptr: *Surface,
        direction: apprt.action.GotoSplit,
    ) void {
        const action: input.Binding.Action = .{
            .goto_split = switch (direction) {
                .previous => .previous,
                .next => .next,
                .up => .up,
                .down => .down,
                .left => .left,
                .right => .right,
            },
        };
        _ = ptr.core_surface.performBindingAction(action) catch |err| {
            log.err("error focusing split err={}", .{err});
            return;
        };
    }

    /// Resize the current split by moving the split divider in the given
    /// direction. `direction` specifies which direction the split divider will
    /// move relative to the focused split. `amount` is a fractional value
    /// between 0 and 1 that specifies by how much the divider will move.
    export fn ghostty_surface_split_resize(
        ptr: *Surface,
        direction: apprt.action.ResizeSplit.Direction,
        amount: u16,
    ) void {
        _ = ptr.app.performAction(
            .{ .surface = &ptr.core_surface },
            .resize_split,
            .{ .direction = direction, .amount = amount },
        ) catch |err| {
            log.err("error resizing split err={}", .{err});
            return;
        };
    }

    /// Equalize the size of all splits in the current window.
    export fn ghostty_surface_split_equalize(ptr: *Surface) void {
        _ = ptr.app.performAction(
            .{ .surface = &ptr.core_surface },
            .equalize_splits,
            {},
        ) catch |err| {
            log.err("error equalizing splits err={}", .{err});
            return;
        };
    }

    /// Invoke an action on the surface.
    export fn ghostty_surface_binding_action(
        ptr: *Surface,
        action_ptr: [*]const u8,
        action_len: usize,
    ) bool {
        const action_str = action_ptr[0..action_len];
        const action = input.Binding.Action.parse(action_str) catch |err| {
            log.err("error parsing binding action action={s} err={}", .{ action_str, err });
            return false;
        };

        return ptr.core_surface.performBindingAction(action) catch |err| {
            log.err("error performing binding action action={f} err={}", .{ action, err });
            return false;
        };
    }

    /// Complete a clipboard read request started via the read callback
    /// with the representations that could be served and, if requested,
    /// the listing of available MIME types. All memory is borrowed for
    /// the duration of the call. This can only be called once for a given
    /// request. Once it is called with a request the request pointer will
    /// be invalidated.
    ///
    /// The terminal id of a surface: the number `terminal_list` reports for
    /// it and every tool takes, written `0x%016llx`. Zero for NULL, and no
    /// terminal has zero.
    ///
    /// This is what a host writes as `terminal.id` beside a screenshot the
    /// person took themselves (`dev-docs/poltergeist/screenshot.md`, 11);
    /// the surface handle it already holds is a pointer and names nothing.
    export fn ghostty_surface_poltergeist_id(surface: ?*Surface) u64 {
        const s = surface orelse return 0;
        return poltergeistpkg.Bus.idOf(&s.core_surface);
    }

    /// The tab this terminal is in has been closed, and the terminal is
    /// still alive -- the host keeps it so that the close can be undone.
    ///
    /// The core learns that a terminal is gone when it is destroyed, which
    /// for a host that keeps closed tabs is later, by however long the undo
    /// lasts. Whatever was waiting on this terminal and has no use for one
    /// in a closed tab is told now (`Surface.poltergeistTabClosed`). A host
    /// that destroys a terminal as it closes its tab has no need to call
    /// this.
    export fn ghostty_surface_poltergeist_tab_closed(surface: ?*Surface) void {
        const s = surface orelse return;
        s.core_surface.poltergeistTabClosed();
    }

    /// Whether this terminal is in a window or tab that could show it, as
    /// the host now knows (task 2682). The host is the only side that can
    /// see a window, so this is its answer to a question only it can
    /// answer -- and the events that change the answer are its to name: a
    /// tab closed and kept for the undo, a pane closed inside a tab (same),
    /// and either of those undone.
    ///
    /// A host that destroys a terminal with its tab never calls this: the
    /// terminal goes, and the core hears that by itself. One that never
    /// calls it leaves every terminal housed, which is what it was before
    /// this existed and is right for every host whose terminals can all be
    /// seen.
    export fn ghostty_surface_poltergeist_housed(surface: ?*Surface, housed: bool) void {
        const s = surface orelse return;
        s.core_surface.poltergeistHoused(housed);
    }

    /// To deny a request use ghostty_surface_deny_clipboard_request
    /// instead.
    export fn ghostty_clipboard_request_is_paste(
        state: ?*const apprt.ClipboardRequest,
    ) bool {
        const req = state orelse return false;
        return apprt.isUserPaste(std.meta.activeTag(req.*));
    }

    /// Complete a clipboard request.
    export fn ghostty_surface_complete_clipboard_request(
        ptr: *Surface,
        complete: *const ClipboardComplete,
        state: *apprt.ClipboardRequest,
    ) void {
        ptr.completeClipboardRequest(complete, state);
    }

    /// Deny a clipboard read request started via the read callback,
    /// e.g. because the user rejected a confirmation prompt. Request
    /// types whose protocol expects an answer have their denial reply
    /// written to the pty. The request pointer is invalidated.
    export fn ghostty_surface_deny_clipboard_request(
        ptr: *Surface,
        state: *apprt.ClipboardRequest,
    ) void {
        ptr.denyClipboardRequest(state);
    }

    export fn ghostty_surface_inspector(ptr: *Surface) ?*Inspector {
        return ptr.initInspector() catch |err| {
            log.err("error initializing inspector err={}", .{err});
            return null;
        };
    }

    export fn ghostty_inspector_free(ptr: *Surface) void {
        ptr.freeInspector();
    }

    export fn ghostty_inspector_set_size(ptr: *Inspector, w: u32, h: u32) void {
        ptr.updateSize(w, h);
    }

    export fn ghostty_inspector_set_content_scale(ptr: *Inspector, x: f64, y: f64) void {
        ptr.updateContentScale(x, y);
    }

    export fn ghostty_inspector_mouse_button(
        ptr: *Inspector,
        action: input.MouseButtonState,
        button: input.MouseButton,
        mods: c_int,
    ) void {
        ptr.mouseButtonCallback(
            action,
            button,
            @bitCast(@as(
                input.Mods.Backing,
                @truncate(@as(c_uint, @bitCast(mods))),
            )),
        );
    }

    export fn ghostty_inspector_mouse_pos(ptr: *Inspector, x: f64, y: f64) void {
        ptr.cursorPosCallback(x, y);
    }

    export fn ghostty_inspector_mouse_scroll(
        ptr: *Inspector,
        x: f64,
        y: f64,
        scroll_mods: c_int,
    ) void {
        ptr.scrollCallback(
            x,
            y,
            @bitCast(@as(u8, @truncate(@as(c_uint, @bitCast(scroll_mods))))),
        );
    }

    export fn ghostty_inspector_key(
        ptr: *Inspector,
        action: input.Action,
        key: input.Key,
        c_mods: c_int,
    ) void {
        ptr.keyCallback(
            action,
            key,
            @bitCast(@as(
                input.Mods.Backing,
                @truncate(@as(c_uint, @bitCast(c_mods))),
            )),
        ) catch |err| {
            log.err("error processing key event err={}", .{err});
            return;
        };
    }

    export fn ghostty_inspector_text(
        ptr: *Inspector,
        str: [*:0]const u8,
    ) void {
        ptr.textCallback(std.mem.sliceTo(str, 0));
    }

    export fn ghostty_inspector_set_focus(ptr: *Inspector, focused: bool) void {
        ptr.focusCallback(focused);
    }

    /// Sets the window background blur on macOS to the desired value.
    /// I do this in Zig as an extern function because I don't know how to
    /// call these functions in Swift.
    ///
    /// This uses an undocumented, non-public API because this is what
    /// every terminal appears to use, including Terminal.app.
    export fn ghostty_set_window_background_blur(
        app: *App,
        window: *anyopaque,
    ) void {
        // This is only supported on macOS
        if (comptime builtin.target.os.tag != .macos) return;

        const config = &app.config;

        // Do nothing if we don't have background transparency enabled
        if (config.@"background-opacity" >= 1.0) return;

        const nswindow = objc.Object.fromId(window);
        _ = CGSSetWindowBackgroundBlurRadius(
            CGSDefaultConnectionForThread(),
            nswindow.msgSend(usize, objc.sel("windowNumber"), .{}),
            @intCast(config.@"background-blur".cval()),
        );
    }

    /// See ghostty_set_window_background_blur
    extern "c" fn CGSSetWindowBackgroundBlurRadius(*anyopaque, usize, c_int) i32;
    extern "c" fn CGSDefaultConnectionForThread() *anyopaque;

    // Darwin-only C APIs.
    const Darwin = struct {
        export fn ghostty_surface_set_display_id(ptr: *Surface, display_id: u32) void {
            const surface = &ptr.core_surface;
            _ = surface.renderer_thread.mailbox.push(
                global.io(),
                .{ .macos_display_id = display_id },
                .{ .forever = {} },
            );
            surface.renderer_thread.wakeup.notify() catch {};
        }

        /// This returns a CTFontRef that should be used for quicklook
        /// highlighted text. This is always the primary font in use
        /// regardless of the selected text. If coretext is not in use
        /// then this will return nothing.
        export fn ghostty_surface_quicklook_font(ptr: *Surface) ?*anyopaque {
            // For non-CoreText we just return null.
            if (comptime font.options.backend != .coretext) {
                return null;
            }

            // We'll need content scale so fail early if we can't get it.
            const content_scale = ptr.getContentScale() catch return null;

            // Get the shared font grid. We acquire a read lock to
            // read the font face. It should not be deferred since
            // we're loading the primary face.
            const grid = ptr.core_surface.renderer.font_grid;
            grid.lock.lockSharedUncancelable(global.io());
            defer grid.lock.unlockShared(global.io());

            const collection = &grid.resolver.collection;
            const face = collection.getFace(.{}) catch return null;

            // We need to unscale the content scale. We apply the
            // content scale to our font stack because we are rendering
            // at 1x but callers of this should be using scaled or apply
            // scale themselves.
            const size: f32 = size: {
                const num = face.font.copyAttribute(.size) orelse
                    break :size 12;
                defer num.release();
                var v: f32 = 12;
                _ = num.getValue(.float, &v);
                break :size v;
            };

            const copy = face.font.copyWithAttributes(
                size / content_scale.y,
                null,
                null,
            ) catch return null;

            return copy;
        }

        /// This returns the selected word for quicklook. This will populate
        /// the buffer with the word under the cursor and the selection
        /// info so that quicklook can be rendered.
        ///
        /// This does not modify the selection active on the surface (if any).
        export fn ghostty_surface_quicklook_word(
            ptr: *Surface,
            result: *Text,
        ) bool {
            const surface = &ptr.core_surface;
            surface.renderer_state.mutex.lockUncancelable(global.io());
            defer surface.renderer_state.mutex.unlock(global.io());

            // Get our word selection
            const sel = sel: {
                const screen: *terminal.Screen = surface.renderer_state.terminal.screens.active;
                const pos = try ptr.getCursorPos();
                const pt_viewport = surface.posToViewport(pos.x, pos.y);
                const pin = screen.pages.pin(.{
                    .viewport = .{
                        .x = pt_viewport.x,
                        .y = pt_viewport.y,
                    },
                }) orelse {
                    if (comptime std.debug.runtime_safety) unreachable;
                    return false;
                };
                break :sel surface.io.terminal.screens.active.selectWord(
                    pin,
                    surface.config.selection_word_chars,
                ) orelse return false;
            };

            // Read the selection
            return readTextLocked(ptr, sel, result);
        }

        export fn ghostty_inspector_metal_init(ptr: *Inspector, device: objc.c.id) bool {
            return ptr.initMetal(.fromId(device));
        }

        export fn ghostty_inspector_metal_render(
            ptr: *Inspector,
            command_buffer: objc.c.id,
            descriptor: objc.c.id,
        ) void {
            return ptr.renderMetal(
                .fromId(command_buffer),
                .fromId(descriptor),
            ) catch |err| {
                log.err("error rendering inspector err={}", .{err});
                return;
            };
        }

        export fn ghostty_inspector_metal_shutdown(ptr: *Inspector) void {
            if (ptr.backend) |v| {
                v.deinit();
                ptr.backend = null;
            }
        }
    };

    // OpenGL3 C APIs. This backend is linked in on all non-Darwin
    // targets (see backend-opengl3 in src/build/SharedDeps.zig).
    const OpenGL3 = struct {
        export fn ghostty_inspector_opengl_init(ptr: *Inspector) bool {
            return ptr.initOpenGL();
        }

        export fn ghostty_inspector_opengl_render(ptr: *Inspector) void {
            return ptr.renderOpenGL() catch |err| {
                log.err("error rendering inspector err={}", .{err});
                return;
            };
        }

        export fn ghostty_inspector_opengl_shutdown(ptr: *Inspector) void {
            if (ptr.backend) |v| {
                v.deinit();
                ptr.backend = null;
            }
        }
    };
};
