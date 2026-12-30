/// Build configuration. This is the configuration that is populated
/// during `zig build` to control the rest of the build process.
const Config = @This();

const std = @import("std");
const builtin = @import("builtin");

const ApprtRuntime = @import("../apprt/runtime.zig").Runtime;
const FontBackend = @import("../font/backend.zig").Backend;
const RendererBackend = @import("../renderer/backend.zig").Backend;
const TerminalBuildOptions = @import("../terminal/build_options.zig").Options;
const XCFrameworkTarget = @import("xcframework.zig").Target;
const WasmTarget = @import("../os/wasm/target.zig").Target;
const expandPath = @import("../os/path.zig").expand;

const gtk = @import("gtk.zig");
const GitVersion = @import("GitVersion.zig");
const PolterVersion = @import("PolterVersion.zig");

/// Standard build configuration options.
optimize: std.builtin.OptimizeMode,
target: std.Build.ResolvedTarget,
xcframework_target: XCFrameworkTarget = .universal,
macos_cli_sidecar_requirement: []const u8 = "",
macos_web_release_header: ?[]const u8 = null,
wasm_target: WasmTarget,

/// Comptime interfaces
app_runtime: ApprtRuntime = .none,
renderer: RendererBackend = .opengl,
font_backend: FontBackend = .freetype,

/// Feature flags
x11: bool = false,
wayland: bool = false,
sentry: bool = true,
simd: bool = true,
i18n: bool = true,
wasm_shared: bool = true,

/// Emit the `[rphase]` renderer phase log lines.
///
/// The renderer thread can stop inside `drawFrame`, and from outside every
/// way it can stop looks the same: the pane holds its last frame. `[rphase]`
/// names the statement it is about to run, so a log that ends mid-frame says
/// *which* statement it ended at.
///
/// ⚠️ **Off by default because it is unbudgeted.** It prints on the order of
/// two lines per wakeup, which is enough to bury the `[rsz]`, `[blit]` and
/// `[mbox]` lines it is meant to sit alongside. Giving it a budget instead
/// would reintroduce the exact failure it exists to avoid: a pane that has
/// been quiet for a while spends its budget long before it freezes, and
/// "printed nothing" then looks identical to "never reached that statement".
log_render_phase: bool = false,

/// Ghostty exe properties
exe_entrypoint: ExeEntrypoint = .ghostty,
version: std.SemanticVersion = .{ .major = 0, .minor = 0, .patch = 0 },
lib_version: std.SemanticVersion = .{ .major = 0, .minor = 0, .patch = 0 },

/// Polter's own version, `0.10.2135` (`PolterVersion.zig`): what the mac
/// bundle's `CFBundleShortVersionString` and the Windows host's FileVersion
/// say, worked out the same way (task 1786, issue #89). **Not `version`**,
/// which stays Ghostty's numbering on purpose -- see where it is set.
/// Empty when Ghostty is built as a dependency, where there is no Polter.
polter_version: []const u8 = "",

/// Where `polter_version`'s major.minor came from (`PolterVersion.Source`):
/// `tag`, `branch` or `fallback`. A fallback is said wherever the version
/// is (task 1786): `0.1.N` from a detached checkout with no tag is a build
/// that could not tell, not a release called 0.1.
polter_version_source: []const u8 = "",

/// Binary properties
pie: bool = false,
strip: bool = false,
patchelf: ?PatchElf = null,

/// Artifacts
flatpak: bool = false,
snap: bool = false,
emit_bench: bool = false,
emit_docs: bool = false,
emit_exe: bool = false,
emit_helpgen: bool = false,
emit_lib_vt: bool = false,
emit_macos_app: bool = false,
emit_terminfo: bool = false,
emit_termcap: bool = false,
emit_test_exe: bool = false,

/// -Dintegrity-sample: run the terminal's page integrity checks on one call
/// in N instead of every call (issue #53). 1, the default, is every call.
integrity_sample: u32 = 1,
emit_themes: bool = false,
emit_xcframework: bool = false,
emit_webdata: bool = false,
emit_unicode_table_gen: bool = false,

/// Feature gates for libghostty-vt artifacts (-Dvt-features). The full
/// Ghostty application ignores this and always enables everything.
vt_features: TerminalBuildOptions.Features = .{},

/// True when Ghostty is being built as a dependency of another project
/// rather than as the root project.
is_dep: bool = false,

/// Environmental properties
env: *const std.process.Environ.Map,

/// The build metadata stamped when this build cannot name its own commit.
///
/// **It is not a commit. It is the absence of one, written in the shape of
/// one** -- seven hex characters, indistinguishable at a glance from a real
/// abbreviated hash. Anything comparing two builds must special-case this
/// value rather than compare it, because two absences comparing equal would
/// manufacture a match out of two unknowns.
const unknown_commit = "0000000";

/// Say, at build time, that this build cannot name the commit it came from.
///
/// # Why a build that does not know itself must say so
///
/// Without this, the only trace is `unknown_commit` in the version string --
/// and that is a value-shaped absence, so it does not read as a problem to
/// anyone who is not already looking for one. The failure surfaces days
/// later, as a binary whose provenance nobody can establish, and by then the
/// only way to find out is to go looking through artifacts one at a time.
/// **The moment the artifact is made is the only cheap moment.**
///
/// # The two causes are told apart on purpose
///
/// A warning that reported every failure as "git is missing" would be green
/// on both, and it would send the next reader to look for git on a machine
/// that has it. **"The warning fired" and "the warning named the right
/// cause" are two different things**, so the two are worded separately and
/// each says what it actually observed.
///
/// # The legitimate case and the accident are told apart now
///
/// A source tarball ships a `VERSION` file and no `.git`, so a perfectly
/// correct tarball build lands here too. **It used to get the identical
/// warning**, and the comment that stood here said why: whether the version
/// came from a `VERSION` file was not threaded down, so `init` received a
/// string and could not tell where it was read from -- and it named the fix
/// as "a separate change". This is that change.
///
/// Measured before it: a tree with a `VERSION` file and one without, both
/// built outside a git repository, produced **byte-for-byte identical**
/// output -- same two warnings, same `0000000`. So the reader was being asked
/// to tell two opposite situations apart from evidence that contained no
/// difference.
///
/// # The version string is deliberately unchanged
///
/// Both cases still stamp `0000000`, and that is on purpose. That literal is
/// a **two-language shared convention** (task 212; `windows/tools/
/// unknown-commit-sentinel-agrees.py` pins it), and the version string has
/// seven kinds of reader -- the C ABI's `ghostty_info`, the host's pairing
/// check, `+version`, crash reports, the GTK about box. **The ambiguity is
/// created at build time and it is resolved at build time**, in the one place
/// that knows the answer; moving it into the string would make five other
/// consumers care about a distinction only the builder needs.
///
/// # Not the whole answer
///
/// This is only heard by someone watching a build. A build running unattended
/// -- CI, a container -- will print this into a log nobody reads and produce
/// the same unidentifiable artifact. Closing that half means failing the
/// build rather than warning, which is a policy decision and not one this
/// function should make quietly.
fn warnUnknownProvenance(err: anyerror, source: VersionSource) void {
    switch (source) {
        // **Expected, and said as expected.** A tarball has no `.git` to
        // find; `0000000` is the honest answer here rather than a failure,
        // and a reader who is told it is a failure goes looking for a broken
        // git on a machine where nothing is broken.
        .tarball => std.log.info(
            "this build came from a source tarball (a VERSION file), which " ++
                "ships no .git -- so there is no commit to name and the " ++
                "metadata below is the correct answer, not a fault.",
            .{},
        ),
        // **Not expected.** The version came from `build.zig.zon`, so this is
        // somebody's working tree, and a tree that cannot name its own commit
        // is the case this warning was written for.
        .source_tree => std.log.warn(
            "this build has no VERSION file, so it is a source tree -- and a " ++
                "source tree that cannot name its own commit is a problem, " ++
                "not a tarball.",
            .{},
        ),
    }

    switch (err) {
        error.GitNotFound => std.log.warn(
            "this build cannot name its own commit: git is not on PATH.",
            .{},
        ),

        error.GitNotRepository => std.log.warn(
            "this build cannot name its own commit: git ran, but the build " ++
                "root is not a git repository.",
            .{},
        ),

        else => std.log.warn(
            "this build cannot name its own commit: git failed unexpectedly.",
            .{},
        ),
    }

    std.log.warn(
        "the version will be stamped with build metadata '" ++ unknown_commit ++
            "', which is not a commit -- it is this build saying it does not " ++
            "know which tree it came from. Checks that ask whether two " ++
            "artifacts were built together will answer 'not checked'.",
        .{},
    );
}

/// Where the app version came from, which is the one thing `init` cannot
/// tell from the string itself.
///
/// **Two callers' worth of knowledge, one bit wide.** `build.zig` reads a
/// `VERSION` file when there is one (source tarballs ship it) and falls back
/// to `build.zig.zon` otherwise. Both arrive here as a string, and the
/// difference between them is exactly the difference between "no `.git` is
/// expected" and "no `.git` is a problem".
pub const VersionSource = enum {
    /// A `VERSION` file was read: this is a source tarball, which ships no
    /// `.git` by design.
    tarball,
    /// No `VERSION` file: the version came from `build.zig.zon`, so this is
    /// somebody's working tree and a missing repository is a fault.
    source_tree,
};

pub fn init(
    b: *std.Build,
    appVersion: []const u8,
    libVersion: []const u8,
    version_source: VersionSource,
) !Config {
    // Setup our standard Zig target and optimize options, i.e.
    // `-Doptimize` and `-Dtarget`.
    const optimize = b.standardOptimizeOption(.{});

    // Default dependency builds to libghostty-vt-only mode. Consumers can
    // still explicitly disable this to request the full Ghostty build.
    const is_dep = b.dep_prefix.len > 0;
    const emit_lib_vt = b.option(
        bool,
        "emit-lib-vt",
        "Set defaults for a libghostty-vt-only build (disables xcframework, macOS app, and docs).",
    ) orelse is_dep;
    const target = target: {
        var result = b.standardTargetOptions(.{});

        // If we're building for macOS and we're on macOS, we need to
        // use a generic target to workaround compilation issues.
        if (result.result.os.tag == .macos and
            builtin.target.os.tag.isDarwin())
        {
            result = genericMacOSTarget(b, result.query.cpu_arch);
        }

        // On Windows, default to the MSVC ABI so that produced COFF
        // objects (including compiler_rt) are compatible with the MSVC
        // linker. Zig defaults to the GNU ABI which produces objects
        // with invalid COMDAT sections that MSVC rejects (LNK1143).
        // Only override when no explicit ABI was requested.
        if (result.result.os.tag == .windows and
            result.query.abi == null)
        {
            var query = result.query;
            query.abi = .msvc;
            result = b.resolveTargetQuery(query);
        }

        // On wasm, default to enabling the simd128 feature. Every
        // browser engine has supported it since 2023 or earlier
        // (Chrome 91, Firefox 89, Safari 16.4) and it is a large
        // performance win for the terminal hot paths (50%+ on
        // print-heavy VT streams). Only apply when no explicit CPU
        // was requested; targets for exotic non-browser runtimes
        // can opt out with `-Dcpu=generic`.
        if (result.result.cpu.arch.isWasm() and
            result.query.cpu_model == .determined_by_arch_os and
            result.query.cpu_features_add.isEmpty() and
            result.query.cpu_features_sub.isEmpty())
        {
            var query = result.query;
            query.cpu_features_add.addFeature(
                @intFromEnum(std.Target.wasm.Feature.simd128),
            );
            result = b.resolveTargetQuery(query);
        }

        // The full Ghostty build no longer supports iOS; Fail early
        // with a clear message rather than partway through the build.
        if (result.result.os.tag == .ios and !emit_lib_vt) {
            std.log.err(
                "iOS is not a supported target for the full Ghostty build; " ++
                    "only libghostty-vt supports iOS (-Demit-lib-vt)",
                .{},
            );
            return error.UnsupportedTarget;
        }

        // If we have no minimum OS version, we set the default based on
        // our tag. Not all tags have a minimum so this may be null.
        if (result.query.os_version_min == null) {
            result.query.os_version_min = if (emit_lib_vt)
                osVersionMinLibVt(result.result.os.tag)
            else
                osVersionMin(result.result.os.tag);
        }

        break :target result;
    };

    // This is set to true when we're building a system package. For now
    // this is trivially detected using the "system_package_mode" bool
    // but we may want to make this more sophisticated in the future.
    const system_package = b.graph.system_package_mode;

    // This specifies our target wasm runtime. For now only one semi-usable
    // one exists so this is hardcoded.
    const wasm_target: WasmTarget = .browser;

    // Determine whether GTK supports X11 and Wayland. This is always safe
    // to run even on non-Linux platforms because any failures result in
    // defaults.
    const gtk_targets = gtk.targets(b);

    // Grab the environment from build state
    const env = &b.graph.environ_map;

    // We use env vars throughout the build so we grab them immediately here.
    var config: Config = .{
        .optimize = optimize,
        .target = target,
        .wasm_target = wasm_target,
        .is_dep = is_dep,
        .env = env,
    };

    //---------------------------------------------------------------
    // Target-specific properties
    config.macos_cli_sidecar_requirement = b.option(
        []const u8,
        "macos-cli-sidecar-requirement",
        "Publisher-approved signing requirement for the managed CLI sidecar.",
    ) orelse "";
    config.macos_web_release_header = b.option(
        []const u8,
        "macos-web-release-header",
        "The approved polter-web-debugger-release.h generated by prepare-mac-release.",
    );
    config.xcframework_target = b.option(
        XCFrameworkTarget,
        "xcframework-target",
        "The target for the xcframework.",
    ) orelse .universal;

    //---------------------------------------------------------------
    // Comptime Interfaces
    config.font_backend = b.option(
        FontBackend,
        "font-backend",
        "The font backend to use for discovery and rasterization.",
    ) orelse FontBackend.default(target.result, wasm_target);

    config.app_runtime = b.option(
        ApprtRuntime,
        "app-runtime",
        "The app runtime to use. Not all values supported on all platforms.",
    ) orelse ApprtRuntime.default(target.result);

    config.renderer = b.option(
        RendererBackend,
        "renderer",
        "The app runtime to use. Not all values supported on all platforms.",
    ) orelse RendererBackend.default(target.result, wasm_target);

    //---------------------------------------------------------------
    // Feature Flags

    config.flatpak = b.option(
        bool,
        "flatpak",
        "Build for Flatpak (integrates with Flatpak APIs). Only has an effect targeting Linux.",
    ) orelse false;

    config.snap = b.option(
        bool,
        "snap",
        "Build for Snap (do specific Snap operations). Only has an effect targeting Linux.",
    ) orelse false;

    config.sentry = b.option(
        bool,
        "sentry",
        "Build with Sentry crash reporting. Default for macOS is true, false for any other system.",
    ) orelse sentry: {
        switch (target.result.os.tag) {
            .macos, .ios => break :sentry true,

            // Note its false for linux because the crash reports on Linux
            // don't have much useful information.
            else => break :sentry false,
        }
    };

    config.simd = b.option(
        bool,
        "simd",
        "Build with SIMD-accelerated code paths. Results in significant performance improvements.",
    ) orelse simd: {
        // We can't build our SIMD dependencies for Wasm or freestanding
        // targets. Note that we may still use SIMD features in the Wasm-builds.
        if (target.result.cpu.arch.isWasm() or
            target.result.os.tag == .freestanding) break :simd false;

        break :simd true;
    };

    config.wayland = b.option(
        bool,
        "gtk-wayland",
        "Enables linking against Wayland libraries when using the GTK rendering backend.",
    ) orelse gtk_targets.wayland;

    config.x11 = b.option(
        bool,
        "gtk-x11",
        "Enables linking against X11 libraries when using the GTK rendering backend.",
    ) orelse gtk_targets.x11;

    config.log_render_phase = b.option(
        bool,
        "log-render-phase",
        "Log which statement the renderer thread is about to run inside a frame. Verbose; for diagnosing a pane that stops repainting.",
    ) orelse false;

    config.i18n = b.option(
        bool,
        "i18n",
        "Enables gettext-based internationalization. Enabled by default for macOS, for Windows, and for other Unix-like systems like Linux and FreeBSD when using glibc.",
    ) orelse switch (target.result.os.tag) {
        .macos, .ios => true,
        .linux, .freebsd => target.result.isGnuLibC(),

        // **Windows does not link gettext.** Every other target on this list
        // reaches libintl -- Apple through `pkg/libintl`, which says in its
        // own header that it is only for macOS and that its `config.h` was
        // generated on a Mac and copied in; glibc systems through libc. The
        // Windows build instead reads the installed `.mo` file itself, in
        // `src/os/i18n.zig`. The flag means the same thing to every caller
        // either way: `_` returns a translation rather than its argument.
        .windows => true,

        else => false,
    };

    //---------------------------------------------------------------
    // Ghostty Exe Properties

    const version_string = b.option(
        []const u8,
        "version-string",
        "A specific version string to use for the build. " ++
            "If not specified, git will be used. This must be a semantic version.",
    );

    // The commit git reported, if it was asked and answered. Hoisted out of
    // the block below because `lib_version` needs it too: both artifacts are
    // built from one tree and "which tree" is one question, asked twice.
    //
    // Stays null when git was never asked (an explicit version string, or
    // Ghostty built as a dependency) and when it was asked and could not
    // answer. **Explicit beats detected**, in both places it applies.
    var detected_commit: ?[]const u8 = null;

    config.version = if (version_string) |v|
        // If an explicit version is given, we always use it.
        try std.SemanticVersion.parse(v)
    else version: {
        const app_version = try std.SemanticVersion.parse(appVersion);

        // Is ghostty a dependency? If so, skip git detection.
        if (is_dep) break :version .{
            .major = app_version.major,
            .minor = app_version.minor,
            .patch = app_version.patch,
        };

        // If no explicit version is given, we try to detect it from git.
        const vsn = GitVersion.detect(b) catch |err| switch (err) {
            // If Git isn't available we just make an unknown dev version --
            // but we say so. See `warnUnknownProvenance`.
            error.GitNotFound,
            error.GitNotRepository,
            => {
                warnUnknownProvenance(err, version_source);
                break :version .{
                    .major = app_version.major,
                    .minor = app_version.minor,
                    .patch = app_version.patch,
                    .pre = "dev",
                    .build = unknown_commit,
                };
            },

            else => return err,
        };

        // Both break paths below are reached only when git answered, so this
        // covers the tagged release as well as the ordinary one.
        detected_commit = vsn.short_hash;

        // **The tag/version check that used to live here now lives in
        // `tools/release-check.sh`, and the move is the point.**
        //
        // It compared `git describe --exact-match` against Polter's own
        // version and panicked when they differed. It never fired for the
        // person who could act on it: the artefacts of a release are built
        // before the tag exists, so the one who tags never sees it. It fired
        // for **whoever cloned the repository and checked that tag out** --
        // and that person did not choose the tag, does not set the version,
        // and can do nothing about either. The only thing a build-time error
        // can ask of them is to give up.
        //
        // "The tag names the version" is a precondition of an action, not an
        // invariant of a build. It belongs where the action happens.
        //
        // **A second effect went with it, deliberately.** On a tagged build
        // the removed branch also produced a bare `1.3.2` -- no pre-release,
        // no `+commit`. That is upstream's shape, where the tag and
        // `build.zig.zon` are one numbering; here they are two, and the
        // consequence was worse than cosmetic: the host asks whether it and
        // the core it loaded were built together by reading the commit out of
        // the version string, and a string with no `+` in it makes that
        // answer "not checked". **A tagged build is the one users get, and it
        // was the one where that check switched itself off.** So a tagged
        // build now reports the same `1.3.2-<branch>+<commit>` as any other,
        // and the pairing check keeps working on it.
        //
        // Nothing checks the tag name here any more. That is not an
        // oversight to be corrected by adding it back.

        break :version .{
            .major = app_version.major,
            .minor = app_version.minor,
            .patch = app_version.patch,
            .pre = vsn.branch,
            .build = vsn.short_hash,
        };
    };

    // **Polter's version beside Ghostty's** (task 1786, issue #89). The
    // core's `version` above is Ghostty's numbering and has to stay so: it
    // is `TERM_PROGRAM_VERSION` (beside `TERM_PROGRAM=ghostty`, which
    // programs read to decide what a "ghostty" can do), the `XTVERSION`
    // answer, and the string a Windows host reads its pairing commit out
    // of. What a person is shown as the version is Polter's -- the number
    // the mac bundle and the Windows FileVersion already carry -- and the
    // log and `+version` said Ghostty's under Polter's name, on both hosts.
    if (!is_dep) {
        const polter = PolterVersion.detect(b);
        config.polter_version = polter.string;
        config.polter_version_source = @tagName(polter.source);
    }

    // libghostty-vt properties

    const lib_version_string = b.option(
        []const u8,
        "lib-version-string",
        "A specific version string to use for the build of libghostty-vt. " ++
            "If not specified, git will be used. This must be a semantic version.",
    );

    // **Only the build metadata slot is filled in.** `major`, `minor`, `patch`
    // and `pre` come through untouched, so the version libghostty-vt declares
    // to its consumers does not move: SemVer excludes build metadata from
    // precedence, and every place this value reaches a name or an ABI --
    // the versioned dylib filename, the soname, `-current_version` -- reads
    // only major/minor/patch. What changes is `ghostty_build_info` answering
    // `GHOSTTY_BUILD_INFO_VERSION_BUILD`, which the public header already
    // documents as "the build metadata string (e.g. commit hash)". This fills
    // a slot the library's own contract set aside; it does not widen it.
    //
    // Note the `-dev` in `0.1.0-dev` is a statement about the library's API
    // maturity -- 0.1.0 has not been released -- and not the residue of a
    // failed detection. The app version has a `-dev` of its own that *is*
    // that residue, and the two must not be read as the same thing.
    //
    // # When git could not answer, this is left empty on purpose
    //
    // The header says: "Has zero length if no build metadata is present."
    // **Zero length is this library's documented way of saying it does not
    // know**, and it has the property the other one lacks: it does not look
    // like an answer. The full Ghostty build stamps a hex-shaped `0000000`
    // in the same situation, and that is a defect on its own ledger, not a
    // precedent to follow -- a value-shaped absence is exactly what makes a
    // reader stop looking. So the two artifacts deliberately differ here,
    // and the direction of the difference matters: **this is the correct
    // one.** Do not "unify" them by teaching this one to lie too.
    //
    // The build that could not name its commit still says so out loud, once,
    // at build time -- see `warnUnknownProvenance`, which runs for every
    // artifact because version detection happens before any of them exist.
    config.lib_version = if (lib_version_string) |v|
        try std.SemanticVersion.parse(v)
    else lib_version: {
        const base = try std.SemanticVersion.parse(libVersion);
        break :lib_version .{
            .major = base.major,
            .minor = base.minor,
            .patch = base.patch,
            .pre = base.pre,
            .build = base.build orelse detected_commit,
        };
    };

    //---------------------------------------------------------------
    // Binary Properties

    // On NixOS, the built binary from `zig build` needs to patch the interp
    // and rpath into the built binary for it to be portable across the NixOS
    // system it was built for. We default this to true if we can detect we're
    // in a Nix shell.
    //
    // Note that this option is only available on Linux and if building
    // natively.
    //
    // NOTE: Zig does now have an option to pass in the dynamic linker
    // (-Ddynamic-linker), but it does seem to have some issues in 0.16.0 that
    // may be fixed in 0.17.0. We may want to revisit this afterwards; although
    // I'm not too sure if that helps to clean up rpath, this may just be the
    // better option. See https://codeberg.org/ziglang/zig/issues/31760.
    if (b.option(
        []const u8,
        "patch-interp",
        "Inject the supplied path as the dynamic linker in the built binary. " ++
            "Under Nix, this defaults to the dynamic linker found in PATH.",
    )) |interp| {
        PatchElf.setInterp(&config, interp);
    } else patch_interp: {
        if (!(target.result.os.tag == .linux) or !target.query.isNativeCpu()) break :patch_interp;
        if (env.get("IN_NIX_SHELL") == null) break :patch_interp;

        if (b.findProgram(&.{"ld.so"}, &.{})) |ld_so| {
            PatchElf.setInterp(
                &config,
                std.Io.Dir.realPathFileAbsoluteAlloc(b.graph.io, ld_so, b.allocator) catch break :patch_interp,
            );
        } else |_| {}
    }

    if (b.option(
        []const u8,
        "patch-rpath",
        "Inject the supplied colon-delimited search path as the rpath in the built binary. " ++
            "This defaults to LD_LIBRARY_PATH if we're in a Nix shell environment.",
    )) |rpath| {
        PatchElf.setRpath(&config, rpath);
    } else patch_rpath: {
        if (!(target.result.os.tag == .linux) or !target.query.isNativeCpu()) break :patch_rpath;
        if (env.get("IN_NIX_SHELL") == null) break :patch_rpath;

        if (env.get("LD_LIBRARY_PATH")) |ld_library_path| {
            if (ld_library_path.len > 0) {
                PatchElf.setRpath(&config, ld_library_path);
            }
        }
    }

    config.pie = b.option(
        bool,
        "pie",
        "Build a Position Independent Executable. Default true for system packages.",
    ) orelse system_package;

    config.strip = b.option(
        bool,
        "strip",
        "Strip the final executable. Default true for fast and small releases",
    ) orelse switch (optimize) {
        .Debug => false,
        .ReleaseSafe => false,
        .ReleaseFast, .ReleaseSmall => true,
    };

    //---------------------------------------------------------------
    // Artifacts to Emit

    config.emit_lib_vt = emit_lib_vt;

    config.vt_features = features: {
        const list = b.option(
            []const u8,
            "vt-features",
            "Comma-separated libghostty-vt feature modifications applied " ++
                "to the default all-enabled set, -Dcpu style: `+feature` " ++
                "or `feature` enables, `-feature` disables, and `all` " ++
                "means every feature (e.g. `-all,+render-state` for a " ++
                "render-only build). Only applies to lib artifacts.",
        ) orelse break :features .{};
        break :features TerminalBuildOptions.Features.parse(list) catch {
            var valid: std.ArrayList(u8) = .empty;
            inline for (@typeInfo(TerminalBuildOptions.Features).@"struct".fields) |field| {
                if (valid.items.len > 0) try valid.appendSlice(b.allocator, ", ");
                try valid.appendSlice(b.allocator, field.name);
            }
            std.log.err(
                "-Dvt-features={s} contains an unknown feature. Valid features: all, {s}",
                .{ list, valid.items },
            );
            return error.UnknownVtFeature;
        };
    };

    config.emit_exe = b.option(
        bool,
        "emit-exe",
        "Build and install main executables with 'build'",
    ) orelse !config.emit_lib_vt;

    config.emit_test_exe = b.option(
        bool,
        "emit-test-exe",
        "Build and install test executables with 'build'",
    ) orelse false;

    // Measured on #53: with every call checked the Debug test suite ran
    // 487 s, 1 in 4 ran 139 s. 1 in 4 still caught every bookkeeping mutant
    // that full checking caught, at every sampling phase; 1 in 16 did not.
    // A value above 4 is accepted but has not been shown to catch them.
    config.integrity_sample = b.option(
        u32,
        "integrity-sample",
        "Run page integrity checks on 1 call in N (Debug only; 1 = every call, the default; 4 is the measured value)",
    ) orelse 1;
    if (config.integrity_sample == 0) {
        std.log.err(
            "-Dintegrity-sample=0 would turn the page integrity checks off; " ++
                "use 1 for every call, or N > 1 to sample",
            .{},
        );
        return error.InvalidIntegritySample;
    }

    config.emit_unicode_table_gen = b.option(
        bool,
        "emit-unicode-table-gen",
        "Build and install executables that generate unicode tables with 'build'",
    ) orelse false;

    config.emit_bench = b.option(
        bool,
        "emit-bench",
        "Build and install the benchmark executables.",
    ) orelse false;

    config.emit_helpgen = b.option(
        bool,
        "emit-helpgen",
        "Build and install the helpgen executable.",
    ) orelse false;

    config.emit_docs = b.option(
        bool,
        "emit-docs",
        "Build and install auto-generated documentation (requires pandoc)",
    ) orelse emit_docs: {
        // If we are emitting any other artifacts then we default to false.
        if (config.emit_bench or
            config.emit_test_exe or
            config.emit_helpgen or
            config.emit_lib_vt) break :emit_docs false;

        // We always emit docs in system package mode.
        if (system_package) break :emit_docs true;

        // We only default to true if we can find pandoc.
        const path = expandPath(b.graph.io, b.allocator, &b.graph.environ_map, "pandoc") catch
            break :emit_docs false;
        defer if (path) |p| b.allocator.free(p);
        break :emit_docs path != null;
    };

    config.emit_terminfo = b.option(
        bool,
        "emit-terminfo",
        "Install Ghostty terminfo source file",
    ) orelse switch (target.result.os.tag) {
        .windows => true,
        else => switch (optimize) {
            .Debug => true,
            .ReleaseSafe, .ReleaseFast, .ReleaseSmall => false,
        },
    };

    config.emit_termcap = b.option(
        bool,
        "emit-termcap",
        "Install Ghostty termcap file",
    ) orelse switch (optimize) {
        .Debug => true,
        .ReleaseSafe, .ReleaseFast, .ReleaseSmall => false,
    };

    config.emit_themes = b.option(
        bool,
        "emit-themes",
        "Install bundled iTerm2-Color-Schemes Ghostty themes",
    ) orelse true;

    config.emit_webdata = b.option(
        bool,
        "emit-webdata",
        "Build the website data for the website.",
    ) orelse false;

    config.emit_xcframework = b.option(
        bool,
        "emit-xcframework",
        "Build and install the xcframework for the macOS library.",
    ) orelse emit_xcfw: {
        if (!builtin.target.os.tag.isDarwin() or target.result.os.tag != .macos)
            break :emit_xcfw false;
        if (config.emit_lib_vt) {
            // In lib-vt mode default to whether xcodebuild is available,
            // since xcodebuild is required to produce the XCFramework.
            const path = expandPath(b.graph.io, b.allocator, &b.graph.environ_map, "xcodebuild") catch
                break :emit_xcfw false;
            defer if (path) |p| b.allocator.free(p);
            break :emit_xcfw path != null;
        }
        break :emit_xcfw config.app_runtime == .none and
            (!config.emit_bench and
                !config.emit_test_exe and
                !config.emit_helpgen);
    };

    // ⚠️ **The parentheses are load-bearing.** `orelse` binds tighter
    // than `and`, so **without them** this reads
    // `(option orelse !emit_lib_vt) and emit_xcframework` -- the `and` applied
    // to the explicit value too, and `-Demit-macos-app=true` alongside
    // `-Demit-xcframework=false` came out **false**: the build exited 0 having
    // compiled no Swift at all (39/39 steps, no xcodebuild step). Task 371
    // measured it, task 419 added the parentheses.
    //
    // ⚠️ **What that cost is worth writing down**, because the reading it
    // produced looked exactly like every other green: `-Demit-xcframework=false`
    // is the flag people add for speed, so "mac side, exit 0" was collected
    // many times over without a line of Swift being compiled. **The default is
    // unchanged** -- with no `-Demit-macos-app` at all, the app still follows
    // the xcframework. Only the explicit answer is now honoured.
    //
    // ⚠️ **This comment deliberately does not open with the excuse prefix**
    // that `tools/orelse-and-need-parentheses.py` accepts *instead of*
    // parentheses (the one its own documentation names). Leaving one here
    // would mean somebody could delete the parentheses tomorrow and the
    // checker would still pass, excused by a comment describing the very
    // thing that had just come back.
    //
    // ⚠️ And it is not spelled out in full anywhere in this block, because
    // the checker reads this file as text: the first draft of this comment
    // quoted the prefix, and that quotation **was** an excuse -- removing the
    // parentheses left the checker green.
    config.emit_macos_app = b.option(
        bool,
        "emit-macos-app",
        "Build and install the macOS app bundle.",
    ) orelse (!config.emit_lib_vt and config.emit_xcframework);

    //---------------------------------------------------------------
    // System Packages

    // These are all our dependencies that can be used with system
    // packages if they exist. We set them up here so that we can set
    // their defaults early. The first call configures the integration and
    // subsequent calls just return the configured value. This lets them
    // show up properly in `--help`.

    {
        // These dependencies we want to default false if we're on macOS.
        // On macOS we don't want to use system libraries because we
        // generally want a fat binary. This can be overridden with the
        // `-fsys` flag.
        for (&[_][]const u8{
            "freetype",
            "harfbuzz",
            "fontconfig",
            "libpng",
            "zlib",
            "oniguruma",
        }) |dep| {
            _ = b.systemIntegrationOption(
                dep,
                .{
                    // If we're not on darwin we want to use whatever the
                    // default is via the system package mode
                    .default = if (target.result.os.tag.isDarwin()) false else null,
                },
            );
        }

        // These default to false because they're rarely available as
        // system packages so we usually want to statically link them.
        for (&[_][]const u8{
            "glslang",
            "spirv-cross",
            "simdutf",
        }) |dep| {
            _ = b.systemIntegrationOption(dep, .{ .default = false });
        }

        // These are dynamic libraries we default to true, preferring
        // to use system packages over building and installing libs
        // as they require additional ldconfig of library paths or
        // patching the rpath of the program to discover the dynamic library
        // at runtime
        for (&[_][]const u8{"gtk4-layer-shell"}) |dep| {
            _ = b.systemIntegrationOption(dep, .{ .default = true });
        }
    }

    return config;
}

const PatchElf = struct {
    interp: ?[]const u8 = null,
    rpath: ?[]const u8 = null,

    fn setInterp(config: *Config, interp: []const u8) void {
        if (config.patchelf) |*patchelf| {
            patchelf.interp = interp;
            return;
        }

        config.patchelf = .{ .interp = interp };
    }

    fn setRpath(config: *Config, rpath: []const u8) void {
        if (config.patchelf) |*patchelf| {
            patchelf.rpath = rpath;
            return;
        }

        config.patchelf = .{ .rpath = rpath };
    }
};

/// Add a patchelf step for the supplied `artifact`, depending on the supplied
/// `step`, if `patchelf` is present in the config.
pub fn addPatchElf(self: *const Config, artifact: *std.Build.Step.Compile, step: *std.Build.Step) void {
    const b = artifact.step.owner;
    std.debug.assert(b == step.owner);

    if (self.patchelf) |patchelf| {
        const run = std.Build.Step.Run.create(b, "patchelf");
        run.addArgs(&.{"patchelf"});
        if (patchelf.interp) |interp| run.addArgs(&.{ "--set-interpreter", interp });
        if (patchelf.rpath) |rpath| run.addArgs(&.{ "--set-rpath", rpath });
        run.addArtifactArg(artifact);
        step.dependOn(&run.step);
    }
}

/// Configure the build options with our values.
pub fn addOptions(self: *const Config, step: *std.Build.Step.Options) !void {
    // We need to break these down individual because addOption doesn't
    // support all types.
    step.addOption(bool, "flatpak", self.flatpak);
    step.addOption(bool, "snap", self.snap);
    step.addOption(bool, "x11", self.x11);
    step.addOption(bool, "wayland", self.wayland);
    step.addOption(bool, "sentry", self.sentry);
    step.addOption(bool, "simd", self.simd);
    step.addOption(bool, "i18n", self.i18n);
    step.addOption(bool, "log_render_phase", self.log_render_phase);
    step.addOption(ApprtRuntime, "app_runtime", self.app_runtime);
    step.addOption(FontBackend, "font_backend", self.font_backend);
    step.addOption(RendererBackend, "renderer", self.renderer);
    step.addOption(ExeEntrypoint, "exe_entrypoint", self.exe_entrypoint);
    step.addOption(WasmTarget, "wasm_target", self.wasm_target);
    step.addOption(bool, "wasm_shared", self.wasm_shared);

    // Our version. We also add the string version so we don't need
    // to do any allocations at runtime. This has to be long enough to
    // accommodate realistic large branch names for dev versions.
    var app_version_buf: [1024]u8 = undefined;
    step.addOption(std.SemanticVersion, "app_version", self.version);
    step.addOption([:0]const u8, "app_version_string", try std.fmt.bufPrintZ(
        &app_version_buf,
        "{f}",
        .{self.version},
    ));
    step.addOption([]const u8, "polter_version", self.polter_version);
    step.addOption([]const u8, "polter_version_source", self.polter_version_source);
    var lib_version_buf: [1024]u8 = undefined;
    step.addOption(std.SemanticVersion, "lib_version", self.lib_version);
    step.addOption([:0]const u8, "lib_version_string", try std.fmt.bufPrintZ(
        &lib_version_buf,
        "{f}",
        .{self.lib_version},
    ));
    step.addOption(
        ReleaseChannel,
        "release_channel",
        channel: {
            const pre = self.version.pre orelse break :channel .stable;
            if (pre.len == 0) break :channel .stable;
            break :channel .tip;
        },
    );
}

/// Returns the build options for the terminal module. This assumes a
/// Ghostty executable being built. Callers should modify this as needed.
pub fn terminalOptions(
    self: *const Config,
    artifact: TerminalBuildOptions.Artifact,
    optimize: std.builtin.OptimizeMode,
) TerminalBuildOptions {
    return .{
        .artifact = artifact,
        .simd = self.simd,
        .oniguruma = true,
        .c_abi = false,
        // The application requires every feature; only lib artifacts
        // may trim them.
        .features = switch (artifact) {
            .ghostty => .{},
            .lib => self.vt_features,
        },
        .version = switch (artifact) {
            .ghostty => self.version,
            .lib => self.lib_version,
        },
        .slow_runtime_safety = switch (optimize) {
            .Debug => true,
            .ReleaseSafe,
            .ReleaseSmall,
            .ReleaseFast,
            => false,
        },
        .integrity_sample = self.integrity_sample,
    };
}

/// Returns a baseline CPU target retaining all the other CPU configs.
pub fn baselineTarget(self: *const Config, io: std.Io) std.Build.ResolvedTarget {
    // Set our cpu model as baseline. There may need to be other modifications
    // we need to make such as resetting CPU features but for now this works.
    var q = self.target.query;
    q.cpu_model = .baseline;

    // Same logic as build.resolveTargetQuery but we don't need to
    // handle the native case.
    return .{
        .query = q,
        .result = std.zig.system.resolveTargetQuery(io, q) catch
            @panic("unable to resolve baseline query"),
    };
}

/// Rehydrate our Config from the comptime options. Note that not all
/// options are available at comptime, so look closely at this implementation
/// to see what is and isn't available.
pub fn fromOptions() Config {
    const options = @import("build_options");
    return .{
        // Unused at runtime.
        .optimize = undefined,
        .target = undefined,
        .env = undefined,

        .version = options.app_version,
        .flatpak = options.flatpak,
        .app_runtime = std.meta.stringToEnum(ApprtRuntime, @tagName(options.app_runtime)).?,
        .font_backend = std.meta.stringToEnum(FontBackend, @tagName(options.font_backend)).?,
        .renderer = std.meta.stringToEnum(RendererBackend, @tagName(options.renderer)).?,
        .snap = options.snap,
        .exe_entrypoint = std.meta.stringToEnum(ExeEntrypoint, @tagName(options.exe_entrypoint)).?,
        .wasm_target = std.meta.stringToEnum(WasmTarget, @tagName(options.wasm_target)).?,
        .wasm_shared = options.wasm_shared,
        .i18n = options.i18n,
        .log_render_phase = options.log_render_phase,
    };
}

/// Whether release artifacts should omit frame pointers.
///
/// Stripped release builds omit them in general, but we always keep frame
/// pointers on Apple platforms: the Apple arm64 ABI expects x29 to
/// be a valid frame pointer and Apple's profiling and crash reporting
/// tools rely on it for backtraces.
pub fn omitFramePointer(self: *const Config) bool {
    if (self.target.result.os.tag.isDarwin()) return false;
    return self.strip;
}

/// Whether artifacts carry unwind tables.
///
/// **Always yes, including in stripped release builds.** This used to be
/// `if (strip) .none else .sync`, which tied "can this binary be walked" to
/// "does this binary carry symbols" -- two questions with no reason to share
/// an answer. On Windows the cost of that tie was total: `.pdata` held only
/// the C and C++ dependencies, so a crash anywhere in Zig gave a report with
/// one offset in it and nothing else, because the OS could not walk past the
/// faulting frame.
///
/// Measured on the shipping artifact (`x86_64-windows-gnu`, `ReleaseSmall`,
/// `ghostty-internal.dll`) by asking, for each exported code symbol, whether
/// any `RUNTIME_FUNCTION` in `.pdata` covers its RVA:
///
///     before   17,123 entries    7 of 91 exports covered
///     after    21,078 entries   71 of 91 exports covered   +114,688 bytes (+0.45%)
///
/// **The 7 are not a fraction of the same population.** All seven are
/// `ImGui_ImplOpenGL3_*` -- C++ from dcimgui. Of the 84 Zig exports, **none**
/// were covered. The reading is a switch, not a degree, which is why a fix
/// that flips a switch is the right shape for it.
///
/// # 91 of 91 is unreachable, and that is correct
///
/// The 20 exports still uncovered after this change are **all leaf
/// functions**, verified one at a time rather than sampled: disassembled from
/// the shipping DLL, none has a `call`, a `sub rsp`, or a push of a
/// non-volatile register before its first `ret` or tail `jmp`. The x64
/// Windows ABI does not give leaf functions a `RUNTIME_FUNCTION` -- the
/// return address is simply at `[rsp]` -- so their absence is the ABI working,
/// not coverage missing. **The criterion is "every non-leaf export", not
/// "every export"**: a criterion that can never go green and a criterion that
/// was written wrong look the same in someone else's hands.
///
/// # What this does not buy
///
/// Stripped stays stripped, so a walked stack is **a list of RVAs, not a list
/// of function names**. Turning those into names needs a symbol-bearing build
/// of byte-identical code, and today's `-Dstrip=false` is not that: it moves
/// `.text` by 197,072 bytes, while decoupling unwind tables alone moves it by
/// 976. That gap is almost certainly `omit_frame_pointer`, which is still
/// tied to `strip` just above. Untying it is its own task.
pub fn unwindTables(self: *const Config) std.builtin.UnwindTables {
    _ = self;
    return .sync;
}

/// Returns the minimum OS version for the given OS tag. This shouldn't
/// be used generally, it should only be used for Darwin-based OS currently.
pub fn osVersionMin(tag: std.Target.Os.Tag) ?std.Target.Query.OsVersion {
    return switch (tag) {
        // We support back to the earliest officially supported version
        // of macOS by Apple. EOL versions are not supported.
        .macos => .{ .semver = .{
            .major = 13,
            .minor = 0,
            .patch = 0,
        } },

        // This should never happen currently. If we add a new target then
        // we should add a new case here.
        else => null,
    };
}

/// Returns the minimum OS version for lib-vt build.
///
/// This should only be used for Darwin targets.
pub fn osVersionMinLibVt(tag: std.Target.Os.Tag) ?std.Target.Query.OsVersion {
    // lib-vt is the only thing we still build for iOS, so its deployment
    // target lives here rather than in osVersionMin.
    if (tag == .ios) return .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } };
    return osVersionMin(tag);
}

// Returns a ResolvedTarget for a mac with a `target.result.cpu.model.name` of `generic`.
// `b.standardTargetOptions()` returns a more specific cpu like `apple_a15`.
//
// This is used to workaround compilation issues on macOS.
// (see for example https://github.com/mitchellh/ghostty/issues/1640).
pub fn genericMacOSTarget(
    b: *std.Build,
    arch: ?std.Target.Cpu.Arch,
) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = arch orelse builtin.target.cpu.arch,
        .os_tag = .macos,
        .os_version_min = osVersionMin(.macos),
    });
}

/// The possible entrypoints for the exe artifact. This has no effect on
/// other artifact types (i.e. lib, wasm_module).
///
/// The whole existence of this enum is to workaround the fact that Zig
/// doesn't allow the main function to be in a file in a subdirctory
/// from the "root" of the module, and I don't want to pollute our root
/// directory with a bunch of individual zig files for each entrypoint.
///
/// Therefore, main.zig uses this to switch between the different entrypoints.
pub const ExeEntrypoint = enum {
    ghostty,
    helpgen,
    mdgen_ghostty_1,
    mdgen_ghostty_5,
    webgen_config,
    webgen_actions,
    webgen_commands,
};

/// The release channel for the build.
pub const ReleaseChannel = enum {
    /// Unstable builds on every commit.
    tip,

    /// Stable tagged releases.
    stable,
};
