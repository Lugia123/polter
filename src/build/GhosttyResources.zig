const GhosttyResources = @This();

const std = @import("std");
const assert = std.debug.assert;
const Config = @import("Config.zig");
const RunStep = std.Build.Step.Run;
const SharedDeps = @import("SharedDeps.zig");

steps: []*std.Build.Step,

pub fn init(b: *std.Build, cfg: *const Config, deps: *const SharedDeps) !GhosttyResources {
    var steps: std.ArrayList(*std.Build.Step) = .empty;
    errdefer steps.deinit(b.allocator);

    // This is the exe used to generate some build data.
    const build_data_exe = b.addExecutable(.{
        .name = "ghostty-build-data",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main_build_data.zig"),
            .target = b.graph.host,
            .strip = false,
            .omit_frame_pointer = false,
            .unwind_tables = .sync,
            .link_libc = true,
        }),
    });

    deps.help_strings.addImport(build_data_exe);

    // Terminfo
    terminfo: {
        const os_tag = cfg.target.result.os.tag;
        const terminfo_share_dir = if (os_tag == .freebsd)
            "site-terminfo"
        else
            "terminfo";

        // Encode our terminfo
        const run = b.addRunArtifact(build_data_exe);
        run.addArg("+terminfo");
        const wf = b.addWriteFiles();
        const source = wf.addCopyFile(run.captureStdOut(.{}), "ghostty.terminfo");

        if (cfg.emit_terminfo) {
            const source_install = b.addInstallFile(
                source,
                if (os_tag == .freebsd)
                    "share/site-terminfo/ghostty.terminfo"
                else
                    "share/terminfo/ghostty.terminfo",
            );

            try steps.append(b.allocator, &source_install.step);
        }

        // Windows doesn't have the binaries below.
        if (os_tag == .windows) break :terminfo;

        // Convert to termcap source format if thats helpful to people and
        // install it. The resulting value here is the termcap source in case
        // that is used for other commands.
        if (cfg.emit_termcap) {
            const run_step = RunStep.create(b, "infotocap");
            run_step.addArg("infotocap");
            run_step.addFileArg(source);
            const out_source = run_step.captureStdOut(.{});
            _ = run_step.captureStdErr(.{}); // so we don't see stderr

            const cap_install = b.addInstallFile(
                out_source,
                if (os_tag == .freebsd)
                    "share/site-terminfo/ghostty.termcap"
                else
                    "share/terminfo/ghostty.termcap",
            );

            try steps.append(b.allocator, &cap_install.step);
        }

        // Compile the terminfo source into a terminfo database
        {
            const run_step = RunStep.create(b, "tic");
            run_step.addArgs(&.{ "tic", "-x", "-o" });
            const path = run_step.addOutputFileArg(terminfo_share_dir);

            run_step.addFileArg(source);
            _ = run_step.captureStdErr(.{}); // so we don't see stderr

            // Ensure that `share/terminfo` is a directory, otherwise the `cp
            // -R` will create a file named `share/terminfo`
            const mkdir_step = RunStep.create(b, "make share/terminfo directory");
            switch (cfg.target.result.os.tag) {
                // windows mkdir shouldn't need "-p"
                .windows => mkdir_step.addArgs(&.{"mkdir"}),
                else => mkdir_step.addArgs(&.{ "mkdir", "-p" }),
            }

            mkdir_step.addArg(b.fmt(
                "{s}/share/{s}",
                .{ b.install_path, terminfo_share_dir },
            ));

            try steps.append(b.allocator, &mkdir_step.step);

            // Use cp -R instead of Step.InstallDir because we need to preserve
            // symlinks in the terminfo database. Zig's InstallDir step doesn't
            // handle symlinks correctly yet.
            const copy_step = RunStep.create(b, "copy terminfo db");
            copy_step.addArgs(&.{ "cp", "-R" });
            copy_step.addFileArg(path);
            copy_step.addArg(b.fmt("{s}/share", .{b.install_path}));
            copy_step.step.dependOn(&mkdir_step.step);
            try steps.append(b.allocator, &copy_step.step);
        }
    }

    // Shell-integration
    {
        const install_step = b.addInstallDirectory(.{
            .source_dir = b.path("src/shell-integration"),
            .install_dir = .{ .custom = "share" },
            .install_subdir = b.pathJoin(&.{ "ghostty", "shell-integration" }),
            .exclude_extensions = &.{".md"},
        });
        try steps.append(b.allocator, &install_step.step);
    }

    // The group chat transcript page (task 3084).
    //
    // **One page, shipped as files**, the way the skills and plugins are: the
    // mac host serves it over its own scheme out of the bundle's resources,
    // and the Windows host embeds the same directory at compile time. Both
    // hosts read `web/chat/` from the repository, so there is one copy and
    // no build step that could make the two disagree byte for byte.
    //
    // Found as `<resources dir>/polter-chat/index.html`; the scheme handler
    // in `ControlRoomChatPage.swift` is the only reader. `CONTRACT.md` is
    // the wire contract, not an asset, so it is left out -- as are any
    // `.md` files that would otherwise ride along.
    {
        const install_step = b.addInstallDirectory(.{
            .source_dir = b.path("web/chat"),
            .install_dir = .{ .custom = "share" },
            .install_subdir = "polter-chat",
            .exclude_extensions = &.{".md"},
        });
        try steps.append(b.allocator, &install_step.step);
    }

    // Poltergeist skills
    //
    // Shipped as files rather than compiled in, because the whole point of
    // them is that a user can edit one. A copy in the config directory wins
    // over the copy installed here.
    {
        const install_step = b.addInstallDirectory(.{
            .source_dir = b.path("src/poltergeist/skills"),
            .install_dir = .{ .custom = "share" },
            .install_subdir = b.pathJoin(&.{ "ghostty", "poltergeist" }),
        });
        try steps.append(b.allocator, &install_step.step);
    }

    // Poltergeist plugins
    //
    // Shipped the same way as the skills, and found the same way: a copy in
    // the config directory wins over this one, so a user can replace a
    // plugin we ship without touching the bundle. Without this step the
    // plugins in the repository are examples nobody can run -- the lookup
    // path exists and nothing is ever installed into it.
    //
    // A plugin directory may also hold a `settings.json`, which is the
    // defaults it ships with. It rides along here because the exclusion
    // below is `.md` and nothing else; a user's own
    // `<config>/polter/plugins/<key>.json` still wins over it, including
    // when that file switches the plugin off. See `Plugin.Settings`.
    //
    // **The list is written out rather than being "everything in
    // `plugins/`".** A glob ships whatever happens to be in the directory,
    // which is the wrong default in both directions: something added for
    // another purpose ships without anybody deciding it should, and a
    // plugin that stops shipping does so by being deleted rather than by a
    // line changing. Naming what ships makes both of those a diff somebody
    // reads. A new plugin nobody adds a line for is absent, which is the
    // loud direction: it is noticed the first time somebody looks for it.
    //
    // **Three came off this list on 2026-10-25 (task 2207).** `deepseek`,
    // `kimi` and `qwen-code` shipped without ever having been run against
    // the CLI they register with -- two of the three have never seen a
    // machine that had that CLI on it at all (`dev-docs/poltergeist/
    // provisioning.md` said so in its own table: "完全未验"). A plugin that
    // cannot be tested is a plugin whose failures arrive as the user's, so
    // they are out until somebody measures them and adds their line back.
    // **The directories are gone too**, not merely unlisted: leaving them
    // would leave a reader unable to tell "in the tree and not shipping"
    // from "deleted".
    {
        const shipped = [_][]const u8{
            "_sdk",
            "antigravity",
            "archive",
            "claude-code",
            "codex",
            // **The text preview** (task 2779 S7). A page plugin with no
            // `exec`: what it is is a manifest that claims the plain-text
            // and source-file extensions and a page that reads the ticket
            // through the preview bridge and draws it. It ships so that a
            // file of a kind no other plugin answers for is opened as text
            // rather than left blank.
            "edit-text",
            "opencode",
            // **The other major version, as its own plugin** (task 2237):
            // `opencode` serves 1.x and this one 2.x, each declaring which
            // it serves (`serves` in the adapter's inventory), so a machine
            // with one of them has one row rather than two rows over one
            // binary. Both ship: a person may have either version.
            "opencode-v2",
            // **The table preview** (task 3498). A page plugin with no
            // `exec`: it claims `.csv` and `.tsv` **above** `edit-text`,
            // whose default priority would otherwise keep them as plain
            // text. Its page reads the ticket through the preview bridge,
            // decides the encoding with the engine's own `TextDecoder`, and
            // draws the rows itself; the scanner it uses is the same file
            // the Node test under `tools/csv-preview/` runs. Read-only: the
            // manifest declares no `edits`, and the page has no write path.
            "view-csv",
            // **The document preview** (task 3498). A page plugin that
            // claims `.docx`/`.docm` and renders them from their own parts
            // with the vendored docx-preview and JSZip. It is not claimed
            // for the old binary `.doc`, which no free JS renderer reads;
            // that file falls through to whatever the host shows for a file
            // nothing claims.
            "view-doc",
            // **The picture preview** (task 3151). A page plugin with no
            // `exec`, like `edit-text`: it claims the image extensions and
            // `image/*`, and its page reads the ticket through the preview
            // bridge and draws it. What it shows is decided by the file's own
            // first bytes rather than its name, so a text file under a `.png`
            // name is refused instead of drawn as a broken picture.
            "view-image",
            // **The Markdown preview** (task 3156). A page plugin that claims
            // `.md` and its sibling spellings **above** `edit-text`, which
            // claims `.md` as plain text at the default priority: without a
            // higher `priority` the tie would be broken by key and
            // `edit-text` would win. Its page renders the file with the
            // vendored marked and highlight.js, and loads nothing the
            // document names.
            "view-markdown",
            // **The spreadsheet preview** (task 3498). A page plugin that
            // claims the Excel and OpenDocument workbook extensions and
            // draws the selected sheet with the vendored SheetJS Community
            // Edition (Apache-2.0, pinned by sha256 in
            // `tools/build-view-sheet/`). Values and number formats are
            // shown; cell styling is not, because it belongs to SheetJS Pro.
            // Read-only: the manifest declares no `edits`.
            "view-sheet",
            "web-agent",
            "web-debugger",
        };

        for (shipped) |key| {
            const install_step = b.addInstallDirectory(.{
                .source_dir = b.path(b.pathJoin(&.{ "plugins", key })),
                .install_dir = .{ .custom = "share" },
                .install_subdir = b.pathJoin(&.{
                    "ghostty", "polter", "plugins", key,
                }),
                .exclude_extensions = &.{".md"},
            });
            try steps.append(b.allocator, &install_step.step);
        }

        // **The same list, as a file beside the plugins it names**
        // (`polter/plugins/SHIPPED`, task 1683). A Windows release is a
        // zip, and unpacking a new one over an old one never removes a
        // plugin the new one dropped; the core reads this to tell such a
        // leftover from one this release put there (`Plugin.Shipped`).
        // Written from `shipped` itself, so the file and the directories
        // installed cannot name two different sets.
        var list: std.ArrayListUnmanaged(u8) = .empty;
        for (shipped) |key| {
            try list.appendSlice(b.allocator, key);
            try list.append(b.allocator, '\n');
        }
        const wf = b.addWriteFiles();
        const file = wf.add("SHIPPED", list.items);
        const install_list = b.addInstallFileWithDir(
            file,
            .{ .custom = "share" },
            b.pathJoin(&.{ "ghostty", "polter", "plugins", "SHIPPED" }),
        );
        try steps.append(b.allocator, &install_list.step);
    }

    // The font the screenshot tool draws its annotations with, and its
    // license. A file rather than something compiled in: both hosts hand a
    // path to the system's font loader, and a path is what they need. Found
    // as `<resources dir>/polter/fonts/NotoSansSC-Regular.otf`; see
    // `fonts/README.md`.
    {
        const install_step = b.addInstallDirectory(.{
            .source_dir = b.path("fonts"),
            .install_dir = .{ .custom = "share" },
            .install_subdir = b.pathJoin(&.{ "ghostty", "polter", "fonts" }),
            .exclude_extensions = &.{".md"},
        });
        try steps.append(b.allocator, &install_step.step);
    }

    // Themes
    if (cfg.emit_themes) {
        if (b.lazyDependency("iterm2_themes", .{})) |upstream| {
            const install_step = b.addInstallDirectory(.{
                .source_dir = upstream.path(""),
                .install_dir = .{ .custom = "share" },
                .install_subdir = b.pathJoin(&.{ "ghostty", "themes" }),
                .exclude_extensions = &.{".md"},
            });
            try steps.append(b.allocator, &install_step.step);
        }
    }

    // Fish shell completions
    {
        const run = b.addRunArtifact(build_data_exe);
        run.addArg("+fish");
        const wf = b.addWriteFiles();
        _ = wf.addCopyFile(run.captureStdOut(.{}), "ghostty.fish");

        const install_step = b.addInstallDirectory(.{
            .source_dir = wf.getDirectory(),
            .install_dir = .prefix,
            .install_subdir = "share/fish/vendor_completions.d",
        });
        try steps.append(b.allocator, &install_step.step);
    }

    // zsh shell completions
    {
        const run = b.addRunArtifact(build_data_exe);
        run.addArg("+zsh");
        const wf = b.addWriteFiles();
        _ = wf.addCopyFile(run.captureStdOut(.{}), "_ghostty");

        const install_step = b.addInstallDirectory(.{
            .source_dir = wf.getDirectory(),
            .install_dir = .prefix,
            .install_subdir = "share/zsh/site-functions",
        });
        try steps.append(b.allocator, &install_step.step);
    }

    // bash shell completions
    {
        const run = b.addRunArtifact(build_data_exe);
        run.addArg("+bash");
        const wf = b.addWriteFiles();
        _ = wf.addCopyFile(run.captureStdOut(.{}), "ghostty.bash");

        const install_step = b.addInstallDirectory(.{
            .source_dir = wf.getDirectory(),
            .install_dir = .prefix,
            .install_subdir = "share/bash-completion/completions",
        });
        try steps.append(b.allocator, &install_step.step);
    }

    // Vim and Neovim plugin
    {
        const wf = b.addWriteFiles();

        {
            const run = b.addRunArtifact(build_data_exe);
            run.addArg("+vim-syntax");
            _ = wf.addCopyFile(run.captureStdOut(.{}), "syntax/ghostty.vim");
        }
        {
            const run = b.addRunArtifact(build_data_exe);
            run.addArg("+vim-ftdetect");
            _ = wf.addCopyFile(run.captureStdOut(.{}), "ftdetect/ghostty.vim");
        }
        {
            const run = b.addRunArtifact(build_data_exe);
            run.addArg("+vim-ftplugin");
            _ = wf.addCopyFile(run.captureStdOut(.{}), "ftplugin/ghostty.vim");
        }
        {
            const run = b.addRunArtifact(build_data_exe);
            run.addArg("+vim-compiler");
            _ = wf.addCopyFile(run.captureStdOut(.{}), "compiler/ghostty.vim");
        }

        const vim_step = b.addInstallDirectory(.{
            .source_dir = wf.getDirectory(),
            .install_dir = .prefix,
            .install_subdir = "share/vim/vimfiles",
        });
        try steps.append(b.allocator, &vim_step.step);

        const neovim_step = b.addInstallDirectory(.{
            .source_dir = wf.getDirectory(),
            .install_dir = .prefix,
            .install_subdir = "share/nvim/site",
        });
        try steps.append(b.allocator, &neovim_step.step);
    }

    // Sublime syntax highlighting for bat cli tool
    // NOTE: The current implementation requires symlinking the generated
    // 'ghostty.sublime-syntax' file from zig-out to the '~.config/bat/syntaxes'
    // directory. The syntax then needs to be mapped to the correct language in
    // the config file within the '~.config/bat' directory
    // (ex: --map-syntax "/Users/user/.config/ghostty/config.ghostty:Ghostty Config").
    {
        const run = b.addRunArtifact(build_data_exe);
        run.addArg("+sublime");
        const wf = b.addWriteFiles();
        _ = wf.addCopyFile(run.captureStdOut(.{}), "ghostty.sublime-syntax");

        const install_step = b.addInstallDirectory(.{
            .source_dir = wf.getDirectory(),
            .install_dir = .prefix,
            .install_subdir = "share/bat/syntaxes",
        });
        try steps.append(b.allocator, &install_step.step);
    }

    // App (Linux)
    if (cfg.target.result.os.tag == .linux) try addLinuxAppResources(
        b,
        cfg,
        &steps,
    );

    return .{ .steps = steps.items };
}

/// Add the resource files needed to make Ghostty a proper
/// Linux desktop application (for various desktop environments).
fn addLinuxAppResources(
    b: *std.Build,
    cfg: *const Config,
    steps: *std.ArrayList(*std.Build.Step),
) !void {
    assert(cfg.target.result.os.tag == .linux);

    // Background:
    // https://developer.gnome.org/documentation/guidelines/maintainer/integrating.html

    const name = b.fmt("Ghostty{s}", .{
        switch (cfg.optimize) {
            .Debug, .ReleaseSafe => " (Debug)",
            .ReleaseFast, .ReleaseSmall => "",
        },
    });

    const app_id = b.fmt("com.mitchellh.ghostty{s}", .{
        switch (cfg.optimize) {
            .Debug, .ReleaseSafe => "-debug",
            .ReleaseFast, .ReleaseSmall => "",
        },
    });

    const exe_abs_path = b.fmt(
        "{s}/bin/ghostty",
        .{b.install_prefix},
    );

    // The templates that we will process. The templates are in
    // cmake format and will be processed and saved to the
    // second element of the tuple.
    const Template = struct { std.Build.LazyPath, []const u8 };
    const templates: []const Template = templates: {
        var ts: std.ArrayList(Template) = .empty;
        defer ts.deinit(b.allocator);

        // Desktop file so that we have an icon and other metadata
        try ts.append(b.allocator, .{
            b.path("dist/linux/app.desktop.in"),
            b.fmt("share/applications/{s}.desktop", .{app_id}),
        });

        // Service for DBus activation.
        try ts.append(b.allocator, .{
            if (cfg.flatpak)
                b.path("dist/linux/dbus.service.flatpak.in")
            else
                b.path("dist/linux/dbus.service.in"),
            b.fmt("share/dbus-1/services/{s}.service", .{app_id}),
        });

        // `systemd` user service. This is kind of nasty but `systemd` looks for
        // user services in different paths depending on if we are installed
        // as a system package or not (lib vs. share) so we have to handle that
        // here. We might be able to get away with always installing to both
        // because it only ever searches in one... but I don't want to do that
        // hack until we have to.
        //
        // The XDG Freedesktop Portal has a major undocumented requirement
        // for programs that are launched/controlled by `systemd` to interact
        // with the Portal. The unit must be named `app-<appid>.service`. The
        // Portal uses the `systemd` unit name figure out what the program's
        // application ID is and it will only look at unit names that begin with
        // `app-`. I can find no place that this is documented other than by
        // inspecting the code or the issue and PR that introduced this feature.
        // See the following code:
        //
        // https://github.com/flatpak/xdg-desktop-portal/blob/7d4d48cf079147c8887da17ec6c3954acd5a285c/src/xdp-utils.c#L152-L220
        if (!cfg.flatpak) try ts.append(b.allocator, .{
            b.path("dist/linux/systemd.service.in"),
            b.fmt(
                "{s}/systemd/user/app-{s}.service",
                .{
                    if (b.graph.system_package_mode) "lib" else "share",
                    app_id,
                },
            ),
        });

        // AppStream metainfo so that application has rich metadata
        // within app stores
        try ts.append(b.allocator, .{
            b.path("dist/linux/com.mitchellh.ghostty.metainfo.xml.in"),
            b.fmt("share/metainfo/{s}.metainfo.xml", .{app_id}),
        });

        break :templates try ts.toOwnedSlice(b.allocator);
    };

    // Process all our templates
    for (templates) |template| {
        const tpl = b.addConfigHeader(.{
            .style = .{ .cmake = template[0] },
        }, .{
            .NAME = name,
            .APPID = app_id,
            .GHOSTTY = exe_abs_path,
        });

        // Template output has a single header line we want to remove.
        // We use `tail` to do it since its part of the POSIX standard.
        const tail = b.addSystemCommand(&.{ "tail", "-n", "+2" });
        tail.setStdIn(.{ .lazy_path = tpl.getOutputFile() });

        const copy = b.addInstallFile(
            tail.captureStdOut(.{}),
            template[1],
        );

        try steps.append(b.allocator, &copy.step);
    }

    // Right click menu action for Plasma desktop
    try steps.append(b.allocator, &b.addInstallFile(
        b.path("dist/linux/ghostty_dolphin.desktop"),
        "share/kio/servicemenus/com.mitchellh.ghostty.desktop",
    ).step);

    // Right click menu action for Nautilus. Note that this _must_ be named
    // `ghostty.py`. Using the full app id causes problems (see #5468).
    try steps.append(b.allocator, &b.addInstallFile(
        b.path("dist/linux/ghostty_nautilus.py"),
        "share/nautilus-python/extensions/ghostty.py",
    ).step);

    // Various icons that our application can use, including the icon
    // that will be used for the desktop.
    try steps.append(b.allocator, &b.addInstallFile(
        b.path("images/gnome/16.png"),
        "share/icons/hicolor/16x16/apps/com.mitchellh.ghostty.png",
    ).step);
    try steps.append(b.allocator, &b.addInstallFile(
        b.path("images/gnome/32.png"),
        "share/icons/hicolor/32x32/apps/com.mitchellh.ghostty.png",
    ).step);
    try steps.append(b.allocator, &b.addInstallFile(
        b.path("images/gnome/128.png"),
        "share/icons/hicolor/128x128/apps/com.mitchellh.ghostty.png",
    ).step);
    try steps.append(b.allocator, &b.addInstallFile(
        b.path("images/gnome/256.png"),
        "share/icons/hicolor/256x256/apps/com.mitchellh.ghostty.png",
    ).step);
    try steps.append(b.allocator, &b.addInstallFile(
        b.path("images/gnome/512.png"),
        "share/icons/hicolor/512x512/apps/com.mitchellh.ghostty.png",
    ).step);
    // Flatpaks only support icons up to 512x512.
    if (!cfg.flatpak) {
        try steps.append(b.allocator, &b.addInstallFile(
            b.path("images/gnome/1024.png"),
            "share/icons/hicolor/1024x1024/apps/com.mitchellh.ghostty.png",
        ).step);
    }

    try steps.append(b.allocator, &b.addInstallFile(
        b.path("images/gnome/32.png"),
        "share/icons/hicolor/16x16@2/apps/com.mitchellh.ghostty.png",
    ).step);
    try steps.append(b.allocator, &b.addInstallFile(
        b.path("images/gnome/64.png"),
        "share/icons/hicolor/32x32@2/apps/com.mitchellh.ghostty.png",
    ).step);
    try steps.append(b.allocator, &b.addInstallFile(
        b.path("images/gnome/256.png"),
        "share/icons/hicolor/128x128@2/apps/com.mitchellh.ghostty.png",
    ).step);
    try steps.append(b.allocator, &b.addInstallFile(
        b.path("images/gnome/512.png"),
        "share/icons/hicolor/256x256@2/apps/com.mitchellh.ghostty.png",
    ).step);
}

pub fn install(self: *const GhosttyResources) void {
    const b = self.steps[0].owner;
    self.addStepDependencies(b.getInstallStep());
}

pub fn addStepDependencies(
    self: *const GhosttyResources,
    other_step: *std.Build.Step,
) void {
    for (self.steps) |step| other_step.dependOn(step);
}
