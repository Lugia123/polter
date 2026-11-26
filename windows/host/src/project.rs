//! Where this host keeps projects, and what it does with one on disk: a
//! project is a set of tabs and the windows they sit in, each tab a split
//! tree, each pane with its directory, title, command-history handle and
//! who was working in it.
//!
//! **What a project file says and the bytes it is written as are not here.**
//! They are `polter-projectfile` (`windows/projectfile`), which mirrors
//! `src/Project.zig` byte for byte and is checked against the files all
//! three implementations share (`test/project-format/`) by a test that runs
//! off Windows -- this crate's cannot. Read `Project.zig`'s module comment
//! before changing the format. This file re-exports those types, so the
//! rest of the host still says `project::Snapshot`.
//!
//! **The host saves and opens every window and tab of a project** (task
//! 1496): which open tab is which page, saving as things change and opening
//! one whole are `project_session.rs`, by the rules in `polter-projects`.
//!
//! **Why this is not in `polter-split-tree`.** That crate's whole reason to
//! exist is that it knows nothing beyond the shape: no Win32, no libghostty,
//! no serde (see its `Cargo.toml`). `cwd`, `title` and `history` are facts
//! the *host* holds about a surface -- `split_tree::PaneId` is deliberately
//! just an opaque number, per its own doc comment -- so a leaf with those
//! fields cannot be a `split_tree::Node` without dragging host knowledge (and
//! a `serde` dependency) into the one crate that is tested by not having any.
//! This module owns a second, plain-data tree shape instead
//! (`SavedNode`/`SavedLeaf`) that exists only on the way to and from disk.
//! Building an actual tab uses the *existing* `layout::Shape` pipeline
//! (`to_layout_shape` below), not a new one.
//!
//! **`state_dir` is a parameter to `default_dir`, not a decision made
//! there** -- mirroring `Project.zig::defaultDir`, which does the same.
//! What that parameter actually *is* on Windows is settled, though (2026-09-10,
//! decided by the core owner): the same `xdg.state(subdir="polter")` root
//! `App.zig` already resolves for `poltergeist`'s chat/task logs, with
//! `projects` a *sibling* of whatever poltergeist keeps there -- not nested
//! under it. "A project is a terminal feature and should work with
//! poltergeist absent" is the reasoning; see `resolve_state_dir` below for
//! the Windows-side equivalent of that resolution. Note this is **the same
//! root** `plugins::user_dir()` and `session.rs` use (`%LOCALAPPDATA%\polter`,
//! or `session.rs`'s comment calls it), but a different *env-var category* --
//! those two read `XDG_CONFIG_HOME`, projects reads `XDG_STATE_HOME` -- so on
//! a system where a user has actually set both variables to different paths,
//! the two would diverge even though they look like the same folder today.

use std::path::{Path, PathBuf};

use polter_split_tree::{Axis, Node, PaneId};

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

// Only what this host uses today. `Frame`, `Origin` and `Who` -- a window's
// place and the agent in a pane -- are in the crate for whoever starts
// recording them.
pub use polter_projectfile::{
    emit, is_scrollback_name, leaves, leaves_mut, parse_snapshot, to_shape, Agent, Frame, PaneColor, ReadError, SavedLeaf, SavedNode, Snapshot,
    Tab, Window,
};

/// A project name that names no file: nothing is left once it is sanitized.
/// Defined in `polter-projectname` with the rule that produces it.
pub use polter_projectname::InvalidName;

// ---------------------------------------------------------------------------
// Paths
// ---------------------------------------------------------------------------

/// Where projects live under Ghostty's state directory. Caller-supplied, like
/// `Project.zig`'s `defaultDir` -- see the module doc comment on why this file
/// does not resolve `state_dir` itself.
pub fn default_dir(state_dir: &Path) -> PathBuf {
    state_dir.join("projects")
}

/// The Windows-side equivalent of `xdg.state(subdir="polter")`: `%LOCALAPPDATA%`
/// (or `XDG_STATE_HOME` if a user has actually set it) joined with `polter`.
/// The result feeds `default_dir` to get to `…\polter\projects`.
///
/// Mirrors `plugins::user_dir`'s exact shape (env-var priority, `filter` on
/// non-empty, `None` rather than a deeper home-directory fallback if neither
/// is set) rather than `xdg.zig::dir`'s full fallback chain -- that is the
/// convention this host already uses for its own config directory, and there
/// is no report of `LOCALAPPDATA` actually being unset on a real machine to
/// justify the extra fallback `xdg.zig` has for POSIX. If that turns out to
/// matter in practice, this and `plugins::user_dir` should grow the same
/// fallback together, not this one alone.
pub fn resolve_state_dir() -> Option<PathBuf> {
    let base = std::env::var_os("XDG_STATE_HOME")
        .filter(|v| !v.is_empty())
        .or_else(|| std::env::var_os("LOCALAPPDATA").filter(|v| !v.is_empty()))?;
    Some(PathBuf::from(base).join("polter"))
}

/// The path a **new** project with this name is written to, under `dir`
/// (`default_dir`'s return value).
///
/// ⚠️ **Not how an existing project is found.** A project's identity is the
/// file `list` found (`Entry::path`), as on macOS: the rule that names files
/// has changed once (#838) and a file named by an earlier rule must still
/// open. Recomputing a path from a name is right only for the file this
/// build is about to write.
pub fn path_for(dir: &Path, name: &str) -> Result<PathBuf, InvalidName> {
    Ok(dir.join(sanitize_filename(name)?))
}

/// Where the scrollback snapshots of the project saved at `project_file`
/// live: the file's path with its extension replaced by `.scrollback`
/// (`foo.json` -> `foo.scrollback`, and the extensionless `project` that an
/// empty name sanitizes to -> `project.scrollback`).
///
/// ⚠️ **Derived from the file, never from the project's name.** Sanitizing
/// the name a second time is what the first design did, and it assumed every
/// implementation sanitizes alike -- Zig cuts at 200 bytes, Swift at 200
/// Characters (issue #23), so a snapshot would be written into one directory
/// and looked for in another, with nothing reporting it.
pub fn scrollback_dir(project_file: &Path) -> PathBuf {
    polter_settings_shell::projects::scrollback_dir(project_file)
}

/// Remove the snapshots in `dir` that this save did not name.
///
/// **The filter is what this code makes, not a pattern it happens to
/// recognise**: only `is_scrollback_name` files are candidates, and of those
/// only the ones not in `keep`. Anything else in the directory -- including
/// whatever temporary name the core writes before its rename -- is left
/// alone. Returns how many were removed. A missing directory is zero.
///
/// ⚠️ Captures are asynchronous. A capture from an *earlier* save of this
/// project, still queued for a pane index this save no longer has, can land
/// after this has run and leave one orphan behind; the next save removes it.
pub fn prune_scrollback_dir(dir: &Path, keep: &[String]) -> usize {
    let Ok(entries) = std::fs::read_dir(dir) else { return 0 };
    let mut removed = 0;
    for e in entries.flatten() {
        let name = e.file_name();
        let Some(name) = name.to_str() else { continue };
        if is_scrollback_name(name) && !keep.iter().any(|k| k == name) && std::fs::remove_file(e.path()).is_ok() {
            removed += 1;
        }
    }
    removed
}

/// The number in a snapshot name: `7` for `7.snap`. `None` for anything
/// `is_scrollback_name` refuses.
pub fn scrollback_number(name: &str) -> Option<u64> {
    if !is_scrollback_name(name) {
        return None;
    }
    name.strip_suffix(".snap")?.parse().ok()
}

/// A pane's snapshot: which project's directory it is in, and its name there.
/// **Held by the pane, for the pane's life** (`tabs::Pane::scrollback`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Slot {
    /// `scrollback_dir` of the project file. The project's identity for this
    /// purpose: numbers are handed out per project, so a pane saved into two
    /// projects has a number in each.
    pub dir: PathBuf,
    pub name: String,
}

impl Slot {
    /// The slot a pane was restored from, given the absolute path it was
    /// created with (`scrollback_path`). `None` for anything that is not a
    /// snapshot name inside a directory.
    pub fn from_restore_path(path: &str) -> Option<Slot> {
        let p = Path::new(path);
        let name = p.file_name()?.to_str()?;
        if !is_scrollback_name(name) {
            return None;
        }
        Some(Slot { dir: p.parent()?.to_path_buf(), name: name.to_string() })
    }
}

/// Hands out snapshot names that belong to a **pane**, not to a position.
///
/// ⚠️ **Why not "leaf `n` gets `n.snap`"** -- which is what this file first
/// did. Save a project, swap two panes, save it again: each pane's scrollback
/// is written into the file the *other* pane's leaf points at, and on restore
/// each pane shows the other's history. Nothing reports it; it looks like
/// success. The same shape on macOS is `ProjectScrollback.Allocator`, and this
/// follows it: a number is given to a pane the first time it is saved into a
/// project and stays with it, and **no number is ever given out twice** -- a
/// new pane given a closed pane's number would restore the closed pane's
/// history.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Allocator {
    /// The next number to hand out. Written back to the file as
    /// `next_scrollback`.
    pub next: u64,
}

impl Allocator {
    /// `stored` is the file's `next_scrollback`; `in_use` is every snapshot
    /// name the file refers to or the directory holds. Starts past all of
    /// them, so a file that lost its counter -- written before it existed,
    /// by hand, or by a writer that dropped it -- still cannot hand out a
    /// number that is taken.
    pub fn new<'a>(stored: Option<u64>, in_use: impl IntoIterator<Item = &'a str>) -> Allocator {
        let past = in_use.into_iter().filter_map(scrollback_number).map(|n| n + 1).max().unwrap_or(0);
        Allocator { next: stored.unwrap_or(0).max(past) }
    }

    /// The name for a pane in the project whose snapshots live in `dir`: the
    /// one it already has there, or a new one.
    pub fn name_for(&mut self, dir: &Path, current: Option<&Slot>) -> String {
        if let Some(slot) = current.filter(|s| s.dir == dir) {
            if let Some(n) = scrollback_number(&slot.name) {
                self.next = self.next.max(n + 1);
                return slot.name.clone();
            }
        }
        let name = format!("{}.snap", self.next);
        self.next += 1;
        name
    }
}

/// The rule that names a new project file (#838, #23). **It lives in
/// `polter-projectname`, not here**, because this crate's tests cannot run
/// off Windows (see `windows/Cargo.toml`) and the rule's test is the shared
/// table all three implementations run -- here it ran only on the Windows
/// machine, so on the Mac the port is written on, breaking the rule turned
/// nothing red.
pub use polter_projectname::sanitize_filename;

// ---------------------------------------------------------------------------
// Disk I/O
// ---------------------------------------------------------------------------

/// Write the snapshot, replacing whatever project of this name was there.
/// Written to a temp file in `dir` first, then renamed over the target --
/// `std::fs::rename` on Windows replaces an existing destination file, so
/// this is the same atomic-replace shape `session.rs` already uses for its
/// own state file, and the same reason `Project.zig::write` gives: a
/// half-written file is exactly the "half a tree" this format promises never
/// to hand back.
///
/// **Keeps one previous generation** (`<name>.json.prev`) by the rule the
/// macOS side keeps it (settings.md §6.2, `ProjectFileWriter.write`): only
/// when the layout changed, nothing written when only the time would change.
/// The rule is `polter_settings_shell::projects::plan_for`, tested there;
/// this only says what is on disk. `kind` is why it is written: a save, or
/// "Overwrite with Current Tab", **which always keeps what it replaces**
/// (§6.2, 39ae3f040).
///
/// By name: what this file's own tests write with. The host writes the file
/// it has open (`write_file`), which a rename may have moved.
#[cfg(test)]
pub fn write(dir: &Path, snapshot: &Snapshot, kind: WriteKind) -> std::io::Result<()> {
    let path = path_for(dir, &snapshot.name).map_err(|_| {
        std::io::Error::new(std::io::ErrorKind::InvalidInput, "the project name is empty once sanitized")
    })?;
    write_file(&path, snapshot, kind)
}

pub use polter_settings_shell::projects::WriteKind;

/// Write `snapshot` into `path`, deciding about `.prev` by `kind`
/// (`plan_for`). `WriteKind::Rename` simply replaces the file, which is what
/// changing only a project's name in place (a rename, a copy) wants -- that
/// is not a new version of the project.
pub fn write_file(path: &Path, snapshot: &Snapshot, kind: WriteKind) -> std::io::Result<()> {
    use polter_settings_shell::projects::{plan_for, write_keeping_previous};
    // In the writer's own words: there are two things it refuses now (a
    // number that is not finite, a stack that is not one).
    let body = emit(snapshot).map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e.to_string()))?;
    write_keeping_previous(path, body.as_bytes(), plan_for(kind, existing(path, snapshot)))
}

/// What a save of `new` into `path` finds there, as `plan_write` asks. The
/// comparison itself is `polter_projectfile::found_on_disk`, where it is
/// tested; this only reads the file.
fn existing(path: &Path, new: &Snapshot) -> polter_settings_shell::projects::Existing {
    use polter_settings_shell::projects::Existing;
    match std::fs::read(path) {
        Ok(bytes) => polter_projectfile::found_on_disk(&bytes, new),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Existing::Nothing,
        Err(_) => Existing::Unreadable,
    }
}

/// Give the project in `file` -- and its previous generation, when it has
/// one -- the name `name`, in place. A rename and a copy change the file's
/// name on disk; the name *inside* it has to follow, or the listing shows the
/// old one and the next save writes under it.
pub fn set_name(file: &Path, name: &str) -> Result<(), String> {
    let prev = polter_settings_shell::projects::prev_path(file);
    for p in [file.to_path_buf(), prev] {
        match read_file(&p) {
            Ok(mut snap) => {
                snap.name = name.to_string();
                write_file(&p, &snap, WriteKind::Rename).map_err(|e| format!("{}: {e}", p.display()))?;
            }
            Err(ReadError::NotFound) if p != file => {}
            Err(e) => return Err(format!("{}: {e:?}", p.display())),
        }
    }
    Ok(())
}

/// Read the project this build would write under `name` -- the file a save
/// is about to replace. To open a project a person picked, use `read_file`
/// with the path `list` found (see `path_for`). Only the tests read by name.
#[cfg(test)]
pub fn read(dir: &Path, name: &str) -> Result<Snapshot, ReadError> {
    read_file(&path_for(dir, name).map_err(|_| ReadError::InvalidName)?)
}

/// Read the project stored in `path`.
pub fn read_file(path: &Path) -> Result<Snapshot, ReadError> {
    let bytes = match std::fs::read(path) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Err(ReadError::NotFound),
        Err(_) => return Err(ReadError::Corrupt),
    };
    parse_snapshot(&bytes)
}

/// Delete a saved project. `NotFound` if there was no such project -- matches
/// `Project.zig::delete`.
///
/// **Takes the project's snapshot directory with it** (`scrollback_dir`): its
/// snapshots mean nothing without the file that numbers them. That removal is
/// best-effort and after the file, so a failure there leaves orphans rather
/// than a project with its scrollback gone.
pub fn delete(dir: &Path, name: &str) -> Result<(), ReadError> {
    let path = path_for(dir, name).map_err(|_| ReadError::InvalidName)?;
    match std::fs::remove_file(&path) {
        Ok(()) => {
            let _ = std::fs::remove_dir_all(scrollback_dir(&path));
            // The previous generation means nothing without the project.
            let _ = std::fs::remove_file(polter_settings_shell::projects::prev_path(&path));
            Ok(())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Err(ReadError::NotFound),
        Err(_) => Err(ReadError::Corrupt),
    }
}

/// One entry from `list`: enough for a picker without reading every file
/// whole. Matches `Project.zig::Entry`.
#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    pub name: String,
    pub saved_at: i64,
    /// The file this entry was read from. **This is the project's identity**
    /// for opening it -- see `path_for` on why a path is not recomputed from
    /// `name`.
    pub path: PathBuf,
}

/// List saved projects. Best-effort, matching `Project.zig::list`: an entry
/// this build cannot make sense of is skipped rather than failing the whole
/// listing, and a missing directory is an empty list, not an error.
///
/// **Skipping is unchanged; hiding it is not.** A project that fails to read
/// is still left out -- the same in all three implementations, and changing
/// it here alone would make them disagree about which projects exist -- but
/// every one left out is named in `Listing::skipped` with the reason, so the
/// caller can say so. A list that is quietly one short is how a project
/// "disappears" with nothing anywhere to search for.
pub fn list(dir: &Path) -> Listing {
    let mut out = Listing::default();
    let Ok(read_dir) = std::fs::read_dir(dir) else {
        return out;
    };
    for dirent in read_dir.flatten() {
        let path = dirent.path();
        // `.deleted`, `.prev`, snapshot directories and temporary files are
        // not projects; the rule is `polter_settings_shell::projects::listable`.
        let name = dirent.file_name().to_string_lossy().into_owned();
        if !polter_settings_shell::projects::listable(&name, path.is_file()) {
            continue;
        }
        let bytes = match std::fs::read(&path) {
            Ok(b) => b,
            Err(e) => {
                out.skipped.push((path, format!("unreadable: {e}")));
                continue;
            }
        };
        match parse_snapshot(&bytes) {
            Ok(snapshot) => out.entries.push(Entry { name: snapshot.name, saved_at: snapshot.saved_at, path }),
            Err(e) => out.skipped.push((path, e.to_string())),
        }
    }
    out
}

/// What `list` found: the projects, and the `.json` files it left out.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Listing {
    pub entries: Vec<Entry>,
    /// Each file that looked like a project and could not be read as one,
    /// with why. Files that are not `.json` are not projects and are not here.
    pub skipped: Vec<(PathBuf, String)>,
}

// ---------------------------------------------------------------------------
// Rebuild: SavedNode -> the existing layout::Shape wire format
// ---------------------------------------------------------------------------

/// Turn a saved tree into the JSON `layout::parse` already understands, so
/// restoring a project reuses `poltergeist_layout`'s own pipeline
/// (`layout::perform` / `tabs::Op::ApplyLayout`) rather than a second way to
/// build a tab. **No title in it, on purpose** (task 1722): a leaf's
/// `title` is what the program in the pane last reported, and that is never
/// put back -- the program says its own again (`apprt/title.zig`, issue
/// #9). The one name that is put back is one somebody chose, and on this
/// host that is the *tab's* (`title_override`): `project_session::open`
/// renames the tab, `NamedBy::Restored`, right after it is built, from
/// `polter_projects::pages::restored_name` (the tab's `title`, or the one
/// pane in it with `title_chosen`). This function only answers "what shape,
/// with what cwd, what history handle and what scrollback snapshot".
///
/// `snaps` is `scrollback_dir` of the file this snapshot was read from; a
/// leaf's relative `scrollback` name becomes an absolute path under it
/// (`scrollback_path`), which is what `ghostty_surface_config_s` takes.
///
/// Note the axis strings here are `"h"`/`"v"`, `layout.rs`'s convention --
/// **not** `direction_str`'s `"horizontal"`/`"vertical"` above. Two
/// different wire formats; see that function's doc comment.
pub fn to_layout_shape(node: &SavedNode, snaps: &Path) -> serde_json::Value {
    match node {
        // **Every member, as a `stack` cell** (task 1583): the layout
        // pipeline makes each one and the place shows `shown`. Until then
        // only the member in front was opened, and a save afterwards wrote
        // the project without the others.
        SavedNode::Stack { shown, members } => serde_json::json!({
            "stack": members.iter().map(|m| to_layout_shape(&SavedNode::Leaf(m.clone()), snaps)).collect::<Vec<_>>(),
            "shown": (*shown).min(members.len().saturating_sub(1)),
        }),
        SavedNode::Leaf(leaf) => {
            let scrollback = scrollback_path(snaps, leaf);
            let marks = polter_projects::handback::Marks::of(leaf);
            if leaf.cwd.is_empty() && leaf.history.is_empty() && scrollback.is_none() && marks.is_default() {
                serde_json::json!({ "new": null })
            } else {
                let mut new_obj = serde_json::Map::new();
                // What the pane hands back once it is made (task 1700); the
                // defaults are not written, and a cell without the key hands
                // nothing back.
                if !marks.is_default() {
                    let mut m = serde_json::Map::new();
                    if marks.color != polter_projectfile::PaneColor::None {
                        m.insert("color".to_string(), serde_json::Value::String(marks.color.name().to_string()));
                    }
                    if marks.workers == polter_projectfile::Workers::Refused {
                        m.insert("workers".to_string(), serde_json::Value::String("refused".to_string()));
                    }
                    if marks.shielded {
                        m.insert("shielded".to_string(), serde_json::Value::Bool(true));
                    }
                    new_obj.insert("marks".to_string(), serde_json::Value::Object(m));
                }
                if !leaf.cwd.is_empty() {
                    new_obj.insert("cwd".to_string(), serde_json::Value::String(leaf.cwd.clone()));
                }
                if !leaf.history.is_empty() {
                    new_obj.insert("history".to_string(), serde_json::Value::String(leaf.history.clone()));
                }
                if let Some(p) = scrollback {
                    new_obj.insert("scrollback".to_string(), serde_json::Value::String(p));
                }
                serde_json::json!({ "new": new_obj })
            }
        }
        SavedNode::Split { axis, ratio, left, right } => serde_json::json!({
            "split": match axis { Axis::Horizontal => "h", Axis::Vertical => "v" },
            "ratio": ratio,
            "left": to_layout_shape(left, snaps),
            "right": to_layout_shape(right, snaps),
        }),
    }
}

/// The absolute path of `leaf`'s snapshot under `snaps`, as UTF-8 (what the
/// C API takes), or `None` when it has none -- or when its name is not one
/// this format writes, which reading a file already drops but a `SavedLeaf`
/// built some other way might still carry. A path that is not valid Unicode
/// cannot be handed over as UTF-8 and is `None` too: the pane opens without
/// scrollback rather than with a path the core would misread.
pub fn scrollback_path(snaps: &Path, leaf: &SavedLeaf) -> Option<String> {
    if !is_scrollback_name(&leaf.scrollback) {
        return None;
    }
    snaps.join(&leaf.scrollback).to_str().map(str::to_string)
}

/// The other direction: a live tree plus a way to look up each pane's saved
/// metadata, turned into the tree this module saves. Mirrors `layout.rs`'s
/// `describe`, which does the same walk to turn a live tree into
/// `poltergeist_layout`'s reply JSON.
///
/// **The whole tree, not a node**: a place holding a stack is saved as a
/// `stack` node, every member in the order of its tabs (task 1583) --
/// `meta_of` is asked of each in that order, which is the order
/// `leaves`/`leaves_mut` walk them back. `None` for an empty tree.
pub fn describe(tree: &polter_split_tree::Tree, meta_of: &dyn Fn(PaneId) -> SavedLeaf) -> Option<SavedNode> {
    Some(describe_node(tree, tree.root()?, meta_of))
}

fn describe_node(tree: &polter_split_tree::Tree, node: &Node, meta_of: &dyn Fn(PaneId) -> SavedLeaf) -> SavedNode {
    match node {
        Node::Leaf(id) => match tree.stack_of(*id) {
            Some(s) => SavedNode::Stack {
                shown: s.members.iter().position(|m| *m == s.shown).unwrap_or(0),
                members: s.members.iter().map(|m| meta_of(*m)).collect(),
            },
            None => SavedNode::Leaf(meta_of(*id)),
        },
        Node::Split(s) => SavedNode::Split {
            axis: s.axis,
            ratio: s.ratio,
            left: Box::new(describe_node(tree, &s.left, meta_of)),
            right: Box::new(describe_node(tree, &s.right, meta_of)),
        },
    }
}

// ---------------------------------------------------------------------------
// `--polter-host-write-project-fixture=<path>`: the cross-implementation check
// ---------------------------------------------------------------------------

/// Writes the file `Project.zig`'s test suite is meant to read, from this
/// host's own writer -- the same shape as `plugins::write_fixture` /
/// `windows_host_settings.json`, and for the same reason stated there: a
/// unit test on either side alone proves only that an implementation agrees
/// with itself. Carries a quote, a backslash and non-ASCII on purpose, plus
/// a nested split and an empty-metadata leaf, since those are where two JSON
/// writers, and two readers' "field is optional" handling, actually diverge.
///
/// **Not yet wired to a Zig test.** Regenerating this from a real build and
/// checking a fixture into `src/poltergeist/testdata/` is real-machine work
/// (this crate does not run on the platform this comment is being written
/// on) -- tracked to happen in the same session as the other Windows-only
/// verification, not invented by hand here. A hand-typed "fixture" would
/// defeat the one property that makes this check worth having: it has to
/// come out of the shipped binary.
pub fn write_fixture(path: &str) -> bool {
    let right_leaf = SavedNode::Leaf(SavedLeaf {
        cwd: "C:\\work\\repo".to_string(),
        title: "a \"quoted\" title, a backslash \\, and 中文".to_string(),
        // Chosen, so a reader that drops the key is caught. This host never
        // writes it in a save (`project_ui::tab_tree`), but the bytes are
        // the format's.
        title_chosen: true,
        history: "a1b2c3.history".to_string(),
        scrollback: "1.snap".to_string(),
        by_supervisor: false,
        // A mark of each kind, so a reader that drops one is caught.
        supervisor_seat: Some(true),
        color: Some(polter_projectfile::PaneColor::Teal),
        workers: Some(polter_projectfile::Workers::Refused),
        shielded: Some(true),
        agent: Agent::None,
    });
    let left_leaf = SavedNode::Leaf(SavedLeaf::plain("", Agent::Unknown));
    let root = SavedNode::Split {
        axis: Axis::Vertical,
        ratio: 0.4,
        left: Box::new(left_leaf),
        right: Box::new(right_leaf),
    };
    let snapshot = Snapshot {
        name: "fixture project".to_string(),
        saved_at: 1_757_000_000,
        group: None,
        color: PaneColor::None,
        // And a tab name, for the same reason.
        windows: vec![Window { frame: None, front: 0, tabs: vec![Tab { root, title: Some("fixture tab".to_string()) }] }],
        next_scrollback: None, opened_by_supervisor: Vec::new(),
    };

    match emit(&snapshot) {
        Ok(body) => std::fs::write(path, body.as_bytes()).is_ok(),
        Err(_) => false,
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    // Env-var-mutating tests must not run beside each other or anything else
    // that touches XDG_STATE_HOME/LOCALAPPDATA -- same reasoning as
    // `plugins::shipped_tests`'s `ENV_LOCK`.
    static ENV_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn resolve_state_dir_prefers_xdg_state_home_over_localappdata() {
        let _guard = ENV_LOCK.lock().unwrap();
        let prev_xdg = std::env::var_os("XDG_STATE_HOME");
        let prev_local = std::env::var_os("LOCALAPPDATA");

        std::env::set_var("XDG_STATE_HOME", "C:\\xdg-state");
        std::env::set_var("LOCALAPPDATA", "C:\\local-appdata");
        assert_eq!(resolve_state_dir(), Some(PathBuf::from("C:\\xdg-state\\polter")));

        std::env::remove_var("XDG_STATE_HOME");
        assert_eq!(resolve_state_dir(), Some(PathBuf::from("C:\\local-appdata\\polter")));

        std::env::remove_var("LOCALAPPDATA");
        assert_eq!(resolve_state_dir(), None);

        match prev_xdg {
            Some(v) => std::env::set_var("XDG_STATE_HOME", v),
            None => std::env::remove_var("XDG_STATE_HOME"),
        }
        match prev_local {
            Some(v) => std::env::set_var("LOCALAPPDATA", v),
            None => std::env::remove_var("LOCALAPPDATA"),
        }
    }

    // The shared filename table and the NTFS rows are tested in
    // `polter-projectname`, where `cargo test` runs on any machine.

    /// **A project whose file path is past MAX_PATH still saves, lists, opens
    /// and deletes** (issue #29) -- the whole of what this file does to disk.
    ///
    /// ⚠️ **Nothing here adds `\\?\`, and that is not an omission.** Rust's
    /// `std::fs` does it: every path it hands to Windows goes through
    /// `sys::path::windows::maybe_verbatim`, which prefixes anything of 248
    /// UTF-16 units or more (read in the 1.95.0 source; `File::open`,
    /// `create_dir`, `read_dir` call it, `rename`/`remove_file`/`remove_dir_all`
    /// reach it through `with_native_path`). This test is what says so on the
    /// machine, rather than a reading of somebody else's source.
    ///
    /// ⭐ **The positive control comes first and can fail the test.** The same
    /// path is opened with raw `CreateFileW` and no prefix, which must be
    /// refused. If it is not -- long paths are enabled on this machine
    /// (`LongPathsEnabled`) -- then nothing below would have been tested, and
    /// the test says so and fails instead of passing on a machine that cannot
    /// show the problem.
    #[cfg(windows)]
    #[test]
    fn a_project_past_max_path_saves_lists_opens_and_deletes() {
        use std::os::windows::ffi::OsStrExt as _;
        use windows::core::PCWSTR;
        use windows::Win32::Storage::FileSystem::{
            CreateFileW, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, FILE_GENERIC_WRITE, FILE_SHARE_READ,
        };

        let root = std::env::temp_dir().join(format!("polter-project-rs-longpath-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let mut dir = root.clone();
        while dir.as_os_str().encode_wide().count() < 230 {
            dir = dir.join("d".repeat(24));
        }
        let name = "n".repeat(40);
        let file = path_for(&dir, &name).unwrap();
        let units = file.as_os_str().encode_wide().count();
        assert!(units > 260, "the constructed path is only {units} UTF-16 units");
        std::fs::create_dir_all(&dir).expect("create the deep directory");

        // Positive control: the same file, raw, without `\\?\`.
        let mut wide: Vec<u16> = file.as_os_str().encode_wide().collect();
        wide.push(0);
        let raw = unsafe {
            CreateFileW(
                PCWSTR::from_raw(wide.as_ptr()),
                FILE_GENERIC_WRITE.0,
                FILE_SHARE_READ,
                None,
                CREATE_NEW,
                FILE_ATTRIBUTE_NORMAL,
                None,
            )
        };
        if let Ok(h) = raw {
            let _ = unsafe { windows::Win32::Foundation::CloseHandle(h) };
            let _ = std::fs::remove_dir_all(&root);
            panic!(
                "positive control did not fail: a raw CreateFileW of a {units}-unit path succeeded, so \
                 long paths are enabled on this machine and this test cannot show the MAX_PATH case"
            );
        }

        let snap = one_tab(
            &name,
            5,
            Some(SavedNode::Leaf(SavedLeaf { scrollback: "0.snap".to_string(), ..SavedLeaf::plain("C:\\w", Agent::None) })),
            Some(1),
        );
        write(&dir, &snap, WriteKind::Save).expect("write past MAX_PATH");
        assert!(file.exists(), "{file:?} was not written");
        assert_eq!(read_file(&file), Ok(snap.clone()));
        let listing = list(&dir);
        assert_eq!(listing.skipped, Vec::new());
        assert_eq!(listing.entries.len(), 1);
        assert_eq!(listing.entries[0].path, file);

        // The snapshot directory beside it, and pruning inside it.
        let snaps = scrollback_dir(&file);
        std::fs::create_dir_all(&snaps).expect("create the snapshot directory past MAX_PATH");
        std::fs::write(snaps.join("0.snap"), b"x").unwrap();
        std::fs::write(snaps.join("7.snap"), b"x").unwrap();
        assert_eq!(prune_scrollback_dir(&snaps, &["0.snap".to_string()]), 1);

        delete(&dir, &name).expect("delete past MAX_PATH");
        assert!(!file.exists());
        assert!(!snaps.exists(), "{snaps:?} outlived its project");

        let _ = std::fs::remove_dir_all(&root);
    }

    /// The case the table's second column cannot express on its own: a name
    /// with nothing left is refused, never written as a bare `project`.
    #[test]
    fn a_name_with_nothing_left_cannot_be_saved() {
        assert_eq!(sanitize_filename(""), Err(InvalidName));
        let dir = std::env::temp_dir().join(format!("polter-project-rs-empty-{}", std::process::id()));
        let snap = one_tab("", 1, None, None);
        assert!(write(&dir, &snap, WriteKind::Save).is_err());
        assert!(!dir.join("project").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **Opened by the file the listing found**, not by recomputing a path
    /// from the name: a project written under an earlier naming rule (say
    /// the old byte-wise one, which mangled `写`) still opens.
    #[test]
    fn a_project_opens_from_the_file_list_found_even_if_its_name_now_maps_elsewhere() {
        let dir = std::env::temp_dir().join(format!("polter-project-rs-legacy-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let snap = one_tab("写", 7, None, None);
        // The old rule's filename for "写": each UTF-8 byte as its own char.
        let legacy = dir.join("\u{e5}\u{86}\u{99}.json");
        std::fs::write(&legacy, emit(&snap).unwrap()).unwrap();

        let listing = list(&dir);
        assert_eq!(listing.entries.len(), 1);
        assert_eq!(listing.entries[0].path, legacy);
        assert_eq!(read_file(&listing.entries[0].path), Ok(snap));
        assert_eq!(read(&dir, "写"), Err(ReadError::NotFound), "the name alone no longer finds it");

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A project of one window with one tab -- or, with no tree, of nothing.
    fn one_tab(name: &str, saved_at: i64, root: Option<SavedNode>, next_scrollback: Option<u64>) -> Snapshot {
        Snapshot {
            name: name.to_string(),
            saved_at,
            group: None,
            color: PaneColor::None,
            windows: root.map(|root| Window { frame: None, front: 0, tabs: vec![Tab::unnamed(root)] }).into_iter().collect(),
            next_scrollback, opened_by_supervisor: Vec::new(),
        }
    }

    fn sample_tree() -> SavedNode {
        let left = SavedNode::Leaf(SavedLeaf {
            cwd: "/work/repo".to_string(),
            title: "retry.py".to_string(),
            title_chosen: false,
            history: "a1b2c3.history".to_string(),
            scrollback: "0.snap".to_string(),
            by_supervisor: false,
            supervisor_seat: Some(false),
            color: Some(polter_projectfile::PaneColor::Orange),
            workers: Some(polter_projectfile::Workers::Refused),
            shielded: Some(true),
            agent: Agent::None,
        });
        let right = SavedNode::Leaf(SavedLeaf::plain("/work/repo/tests", Agent::None));
        SavedNode::Split { axis: Axis::Horizontal, ratio: 0.62, left: Box::new(left), right: Box::new(right) }
    }

    #[test]
    fn what_is_written_comes_back_exactly() {
        let dir = std::env::temp_dir().join(format!("polter-project-rs-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);

        let snapshot = one_tab("写 retry 装饰器", 1_757_000_000, Some(sample_tree()), None);
        write(&dir, &snapshot, WriteKind::Save).expect("write should succeed");

        let back = read(&dir, "写 retry 装饰器").expect("read should succeed");
        assert_eq!(back, snapshot);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_project_with_no_layout_round_trips_as_an_empty_root() {
        let dir = std::env::temp_dir().join(format!("polter-project-rs-blank-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);

        write(&dir, &one_tab("blank", 1, None, None), WriteKind::Save).unwrap();
        let back = read(&dir, "blank").unwrap();
        assert!(back.tabs().next().is_none());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn delete_removes_a_project_and_reading_it_after_is_not_found() {
        let dir = std::env::temp_dir().join(format!("polter-project-rs-delete-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);

        write(&dir, &one_tab("gone soon", 5, None, None), WriteKind::Save).unwrap();
        delete(&dir, "gone soon").unwrap();
        assert_eq!(read(&dir, "gone soon"), Err(ReadError::NotFound));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn deleting_a_project_that_does_not_exist_is_not_found() {
        let dir = std::env::temp_dir().join(format!("polter-project-rs-delete-missing-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        assert_eq!(delete(&dir, "never existed"), Err(ReadError::NotFound));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn list_finds_every_saved_project_and_skips_a_corrupt_one() {
        let dir = std::env::temp_dir().join(format!("polter-project-rs-list-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);

        write(&dir, &one_tab("alpha", 10, None, None), WriteKind::Save).unwrap();
        write(&dir, &one_tab("beta", 20, None, None), WriteKind::Save).unwrap();
        std::fs::write(dir.join("garbage.json"), b"{not json").unwrap();

        let listing = list(&dir);
        let entries = listing.entries;
        // Left out, as before -- and now said so, by name.
        assert_eq!(listing.skipped.len(), 1, "{:?}", listing.skipped);
        assert_eq!(listing.skipped[0].0, dir.join("garbage.json"));
        assert_eq!(entries.len(), 2);
        assert!(entries.contains(&Entry { name: "alpha".to_string(), saved_at: 10, path: dir.join("alpha.json") }));
        assert!(entries.contains(&Entry { name: "beta".to_string(), saved_at: 20, path: dir.join("beta.json") }));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn listing_a_directory_that_does_not_exist_yet_is_empty_not_an_error() {
        let dir = std::env::temp_dir().join("polter-project-rs-list-does-not-exist-4a1f");
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(list(&dir), Listing::default());
    }

    #[test]
    fn reading_a_project_that_was_never_saved_is_not_found() {
        let dir = std::env::temp_dir().join(format!("polter-project-rs-missing-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        assert_eq!(read(&dir, "no such project"), Err(ReadError::NotFound));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn reading_from_a_directory_that_does_not_exist_yet_is_not_found_too() {
        let dir = std::env::temp_dir().join("polter-project-rs-does-not-exist-9c1f");
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(read(&dir, "whatever"), Err(ReadError::NotFound));
    }

    // What a project file says and how it is read -- the two formats, the
    // strict rules, what a read puts right, and the files all three
    // implementations share -- is tested in `polter-projectfile`, where
    // `cargo test` runs on any machine.

    #[test]
    fn the_snapshot_directory_is_the_project_file_with_its_extension_replaced() {
        // From a file path, not a name: which file a name maps to is
        // `path_for`'s business (and differs between the implementations,
        // issue #23), and this function must not have an opinion on it.
        let dir = Path::new("/state/projects");
        assert_eq!(scrollback_dir(&dir.join("写 retry.json")), dir.join("写 retry.scrollback"));
        assert_eq!(scrollback_dir(&dir.join("v1.2.json")), dir.join("v1.2.scrollback"));
    }

    #[test]
    fn pruning_removes_only_the_snapshots_this_save_did_not_name() {
        let dir = std::env::temp_dir().join(format!("polter-project-rs-prune-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        for f in ["0.snap", "1.snap", "2.snap", "1.snap.tmp", "notes.txt"] {
            std::fs::write(dir.join(f), b"x").unwrap();
        }

        let removed = prune_scrollback_dir(&dir, &["0.snap".to_string(), "2.snap".to_string()]);

        let mut left: Vec<String> =
            std::fs::read_dir(&dir).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
        left.sort();
        assert_eq!(removed, 1);
        assert_eq!(left, ["0.snap", "1.snap.tmp", "2.snap", "notes.txt"]);
        assert_eq!(prune_scrollback_dir(&dir.join("absent"), &[]), 0);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn deleting_a_project_takes_its_snapshot_directory_with_it() {
        let dir = std::env::temp_dir().join(format!("polter-project-rs-delete-snaps-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        write(&dir, &one_tab("with snaps", 1, None, None), WriteKind::Save).unwrap();
        let snaps = scrollback_dir(&path_for(&dir, "with snaps").unwrap());
        std::fs::create_dir_all(&snaps).unwrap();
        std::fs::write(snaps.join("0.snap"), b"x").unwrap();

        delete(&dir, "with snaps").unwrap();
        assert!(!snaps.exists(), "{snaps:?} outlived its project");

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **The floor this allocator exists for**: two panes saved, swapped,
    /// saved again. Each must keep the number it was given, so each leaf
    /// points at the file its own pane writes -- whatever position it is in.
    /// Numbering by position passes every single-pane and every unchanged-
    /// layout test, and fails this one.
    #[test]
    fn a_pane_keeps_its_snapshot_when_the_layout_changes() {
        let dir = Path::new("/p/x.scrollback");
        // Pane A and pane B, by identity; each holds its slot.
        let mut slot_a: Option<Slot> = None;
        let mut slot_b: Option<Slot> = None;

        // First save: A left of B.
        let mut alloc = Allocator::new(None, []);
        let a1 = alloc.name_for(dir, slot_a.as_ref());
        slot_a = Some(Slot { dir: dir.to_path_buf(), name: a1.clone() });
        let b1 = alloc.name_for(dir, slot_b.as_ref());
        slot_b = Some(Slot { dir: dir.to_path_buf(), name: b1.clone() });
        assert_ne!(a1, b1);
        let stored = alloc.next;

        // Second save of the same project, B now left of A.
        let mut alloc = Allocator::new(Some(stored), [a1.as_str(), b1.as_str()]);
        let leaf0 = alloc.name_for(dir, slot_b.as_ref()); // B, now first
        let leaf1 = alloc.name_for(dir, slot_a.as_ref()); // A, now second
        assert_eq!(leaf0, b1, "B's history must stay in B's file after the swap");
        assert_eq!(leaf1, a1, "A's history must stay in A's file after the swap");
    }

    #[test]
    fn a_closed_panes_number_is_never_given_to_a_new_pane() {
        let dir = Path::new("/p/x.scrollback");
        // Saved with two panes (0 and 1); pane 1 then closed and its file
        // pruned. The counter says 2, and a new pane must get 2, not 1.
        let mut alloc = Allocator::new(Some(2), ["0.snap"]);
        let kept = Slot { dir: dir.to_path_buf(), name: "0.snap".to_string() };
        assert_eq!(alloc.name_for(dir, Some(&kept)), "0.snap");
        assert_eq!(alloc.name_for(dir, None), "2.snap");
    }

    #[test]
    fn a_file_that_lost_its_counter_starts_past_every_number_in_use() {
        let mut alloc = Allocator::new(None, ["4.snap", "junk", "1.snap", "../9.snap"]);
        assert_eq!(alloc.name_for(Path::new("/p/x.scrollback"), None), "5.snap");
        // A stored counter behind what is on disk loses to what is on disk.
        let mut alloc = Allocator::new(Some(2), ["6.snap"]);
        assert_eq!(alloc.name_for(Path::new("/p/x.scrollback"), None), "7.snap");
    }

    #[test]
    fn a_slot_from_another_project_is_not_reused_here() {
        let here = Path::new("/p/this.scrollback");
        let other = Slot { dir: PathBuf::from("/p/other.scrollback"), name: "0.snap".to_string() };
        let mut alloc = Allocator::new(Some(3), []);
        assert_eq!(alloc.name_for(here, Some(&other)), "3.snap");
    }

    #[test]
    fn a_restore_path_gives_back_the_panes_slot() {
        let p = Path::new("/p/x.scrollback").join("4.snap");
        assert_eq!(
            Slot::from_restore_path(p.to_str().unwrap()),
            Some(Slot { dir: PathBuf::from("/p/x.scrollback"), name: "4.snap".to_string() })
        );
        assert_eq!(Slot::from_restore_path("/p/x.scrollback/notes.txt"), None);
    }

    #[test]
    fn to_layout_shape_turns_a_scrollback_name_into_a_path_under_the_snapshot_directory() {
        let snaps = Path::new("/p/x.scrollback");
        let shape = to_layout_shape(&sample_tree(), snaps);
        assert_eq!(shape["left"]["new"]["scrollback"], snaps.join("0.snap").to_str().unwrap());
        assert!(shape["right"]["new"].get("scrollback").is_none());
    }

    #[test]
    fn to_layout_shape_carries_cwd_and_shape_but_not_title_or_history() {
        let shape = to_layout_shape(&sample_tree(), Path::new("/p/x.scrollback"));
        assert_eq!(shape["split"], "h");
        assert_eq!(shape["left"]["new"]["cwd"], "/work/repo");
        // title/history are not part of layout::Shape at all -- this is the
        // lossy direction the doc comment on to_layout_shape describes.
        assert!(shape["left"]["new"].get("title").is_none());
        assert_eq!(shape["right"]["new"]["cwd"], "/work/repo/tests");
    }

    /// Task 1583: a place holding a stack is saved as a stack -- every
    /// member, in tab order, which is in front -- survives the file, and
    /// opens as one place holding all of them again. Until then only the
    /// member in front was opened, and the next save lost the rest.
    #[test]
    fn a_stack_is_saved_whole_and_opens_whole() {
        use polter_split_tree::{NewSplit, Tree};

        // 1 | (2 behind 3, 3 in front)
        let live = Tree::with_pane(1).insert(2, 1, NewSplit::Right).unwrap().stacking(3, 2).unwrap();
        let saved = describe(&live, &|id: PaneId| SavedLeaf::plain(&format!("/pane/{id}"), Agent::Unknown)).unwrap();
        let SavedNode::Split { right, .. } = &saved else { panic!("expected a split: {saved:?}") };
        assert_eq!(
            **right,
            SavedNode::Stack { shown: 1, members: vec![SavedLeaf::plain("/pane/2", Agent::Unknown), SavedLeaf::plain("/pane/3", Agent::Unknown)] }
        );
        // The order `meta_of` was asked in is the order the leaves walk.
        let cwds: Vec<String> = leaves(&saved).iter().map(|l| l.cwd.clone()).collect();
        assert_eq!(cwds, ["/pane/1", "/pane/2", "/pane/3"]);

        // Through the file and back.
        let snapshot = Snapshot {
            name: "stacked".to_string(),
            saved_at: 1,
            group: None,
            color: PaneColor::None,
            windows: vec![Window { frame: None, front: 0, tabs: vec![Tab::unnamed(saved.clone())] }],
            next_scrollback: None, opened_by_supervisor: Vec::new(),
        };
        let bytes = emit(&snapshot).expect("a stack is written");
        let back = parse_snapshot(bytes.as_bytes()).expect("and read");
        assert_eq!(back.windows[0].tabs[0].root, saved);

        // Opened: one place holding both, the one that was in front in front.
        let shape = to_layout_shape(&saved, Path::new("/p/x.scrollback"));
        assert_eq!(shape["right"]["shown"], 1);
        assert_eq!(shape["right"]["stack"][0]["new"]["cwd"], "/pane/2");
        assert_eq!(shape["right"]["stack"][1]["new"]["cwd"], "/pane/3");
        let parsed = crate::layout::parse_project(&shape).expect("the layout reads it");
        let mut made = vec![11, 12, 13].into_iter();
        let tree = crate::layout::to_tree(&parsed, &mut made, &|_| None).expect("and builds it");
        assert_eq!(tree.shown_panes(), [11, 13]);
        assert_eq!(tree.members(), [11, 12, 13]);
    }

    #[test]
    fn describe_walks_a_live_tree_into_a_saved_one() {
        use polter_split_tree::Split;

        let live = Node::Split(Box::new(Split {
            axis: Axis::Vertical,
            ratio: 0.5,
            left: Node::Leaf(1),
            right: Node::Leaf(2),
        }));

        let saved = describe(&polter_split_tree::Tree::with_root(live), &|id: PaneId| SavedLeaf::plain(&format!("/pane/{id}"), Agent::Unknown)).unwrap();

        match saved {
            SavedNode::Split { axis, left, right, .. } => {
                assert_eq!(axis, Axis::Vertical);
                assert_eq!(*left, SavedNode::Leaf(SavedLeaf::plain("/pane/1", Agent::Unknown)));
                assert_eq!(*right, SavedNode::Leaf(SavedLeaf::plain("/pane/2", Agent::Unknown)));
            }
            _ => panic!("expected a split"),
        }
    }
}
