//! Polter's Windows host: a terminal window, its tabs, its keyboard and its
//! input method, driven by libghostty.
//!
//! Branding: everything user-visible here is **Polter** -- the window classes,
//! the default window title, the log header, the binary name. Internal
//! artifacts keep the upstream Ghostty names (ghostty-internal.dll,
//! ghostty-vt.dll, the C API symbols) so that merging upstream stays cheap.
//! This is the same split macOS already uses. See dev-docs/windows/development.md
//! section 4.2.
//!
//! Four contracts this host must satisfy. **None of them fails loudly**, which
//! is why each one is written down where it is honoured:
//!
//!  1. `CS_OWNDC` on the class of the window a surface is bound to --
//!     `wgl.init()` calls `GetDC` once and holds that HDC for the life of the
//!     GL context. Without a per-window DC that handle comes from a 5-entry
//!     system cache and is not ours to keep. Here that is the *surface* class
//!     (`tabs.rs`), not the frame: one surface, one HWND, for its whole life.
//!  2. Swallow `WM_ERASEBKGND` -- otherwise GDI paints the class background
//!     over the GL back buffer and the result flickers.
//!  3. Push size and DPI -- `ghostty_surface_config_s` has no width/height;
//!     the core hardcodes 800x600 until the host calls `set_size`, and it
//!     never learns about a DPI change unless `set_content_scale` is called.
//!  4. Offer every keystroke to `ITfKeystrokeMgr` **before** dispatching it,
//!     and do not dispatch what it takes. Reversing that order does not fail
//!     -- it just drops the occasional key while typing.
//!
//! Two threads matter. `action_cb` arrives on whichever thread the core is on,
//! so anything that touches windows is queued and run on the main thread; see
//! `tabs.rs`. TSF is apartment-bound to the main thread and is only ever
//! touched from there.

//! # Why this is a GUI subsystem binary
//!
//! **A console subsystem binary launched from Explorer is given a console
//! window by Windows, and nobody asked for it.** That window was Polter's
//! second window: it opened beside the terminal and scrolled, because
//! `log_line` printed every line to stdout and `GHOSTTY_LOG=stderr` sent
//! libghostty's own log to the same place. It is a black box a user cannot
//! close without killing the program.
//!
//! **The debug build carries the same attribute, and that is deliberate.**
//! The obvious concession -- hide it in release, keep it in debug -- makes the
//! debug build differ from the shipped one *on exactly the axis being fixed*:
//! whether this process has a console decides whether a console child
//! (a `.ps1` plugin) inherits ours or is given a window of its own. A build
//! that cannot reproduce the defect cannot be used to verify the repair.
//!
//! **What a console was carrying, and where each part went instead.** Nothing
//! here may quietly become "no output":
//!
//!  - `log_line`'s stdout copy: **deleted**. The file copy was always the one
//!    this program trusts (flushed per line; it is the artifact that leaves
//!    the machine), and the stdout copy also took Rust's global stdout lock on
//!    a path the watchdog must never block on -- see `wd_log`.
//!  - libghostty's log, which on Windows has **no sink but stderr**
//!    (`global.zig` parses `GHOSTTY_LOG` into a struct whose only other field
//!    is macOS unified logging): `adopt_std_handles` gives stderr a real file
//!    when Windows gave us nothing, so those lines keep landing in the log.
//!  - the default panic hook's backtrace, which also goes to stderr: same
//!    answer, and that is why `adopt_std_handles` runs *before*
//!    `install_panic_hook`.
//!
//! **What this does cost**: a `+action` run by hand from a terminal
//! (`polter-host.exe +chat`) no longer paints on that terminal -- a GUI
//! subsystem process does not attach to the console that started it. A
//! `+mcp` server started by an agent CLI is unaffected, because there the
//! stdio handles are inherited pipes rather than a console.
//!
//! # The subsystem is chosen in `build.rs` now, and there are two of them
//!
//! **`#![windows_subsystem = "windows"]` used to stand on the line below.**
//! It is gone from here, and nothing about the decision above changed: the
//! GUI binary must still have no console, for the reason a user reported --
//! a second window scrolling the log, every run.
//!
//! What changed is that **one crate root now produces two binaries**, and a
//! crate-root attribute cannot answer twice:
//!
//!   * **`polter-host.exe` -- GUI.** What a person starts. No console.
//!   * **`polter-cli.exe` -- console.** The same program, linked for the
//!     console subsystem, and what a `+action` is run as.
//!
//! **Why the second one has to exist.** The cost recorded above turned out to
//! reach further than the terminal a person types in. A chat tab spawns this
//! program into a **ConPTY pseudoconsole**, and a pseudoconsole is a console:
//! the GUI build does not attach to it either, so it received no standard
//! handles at all, `vaxis`'s first `GetConsoleMode` failed with
//! `InvalidHandle`, and the tab was dead 146 ms after it appeared -- looking,
//! from the outside, exactly like a tab that never finished loading.
//!
//! **`AttachConsole(ATTACH_PARENT_PROCESS)` is not the answer for that path**,
//! and the paragraph above is why: the parent is this GUI process, which has
//! no console to attach to. It remains the answer for the hand-run case.
//!
//! ⚠️ **The failure to watch for is silence.** Remove the `build.rs`
//! arguments and `rustc` quietly defaults both binaries to the console
//! subsystem; the build stays green and the second window comes back. The
//! criterion is the `Subsystem` byte in each PE optional header (2 = GUI,
//! 3 = console), not a successful build. See `subsystems()` in `build.rs`.

mod capture;
mod chat_feed;
mod chat_native;
mod markdown_service;
mod chat_read;
mod close_scope;
mod control_room;
mod control_room_keys;
mod control_room_source;
mod ctxmenu;
mod divider;
mod elsewhere_frame;
mod exit_tabs;
mod dnd;
mod ffi;
mod keybinds;
mod keys;
mod highlight;
mod hud;
mod i18n;
mod inspector;
mod journal;
mod keyseq;
mod app_language;
mod language;
mod links;
mod polter_links;
mod layout;
mod menu;
mod mouse;
mod notify;
mod overlay;
mod osk;
mod palette;
mod pane_frames;
mod panedrag;
mod personas;
mod plugins;
mod gdi_text;
mod general_ui;
mod logs_ui;
mod plugins_ui;
mod plugin_page;
mod webview_host;
mod preview_page;
mod chat_page;
mod polterclose;
mod project;
mod project_picker;
mod project_session;
mod project_link_ui;
mod project_ui;
mod projects_ui;
mod prompt;
mod settings_win;
mod quick;
mod reload;
mod reopen;
mod roles;
mod roles_ui;
mod session;
mod winid;
mod worker_mentions;
mod winnav;
mod wintitle;
mod search;
mod search_counter;
mod shell;
mod shot;
mod software_render;
mod terminal_id;
mod shot_agent;
mod shots;
mod shellopen;
mod shell_menu;
mod strip;
mod swatch_menu;
mod tabs;
mod taskbar;
mod toast;
mod termcolor;
mod theme;
mod uifont;
mod tsf;
mod uia;
mod update;

use ffi::*;
use std::cell::RefCell;
use std::ffi::{c_void, CString};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicPtr, AtomicU32, AtomicU64, Ordering};

use windows::core::{s, w, Interface, PCWSTR};
use windows::Win32::Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{InvalidateRect, HBRUSH};
use windows::Win32::System::LibraryLoader::{
    GetModuleFileNameW, GetModuleHandleW, GetProcAddress, LoadLibraryA,
};
use windows::Win32::UI::HiDpi::{
    GetDpiForWindow, SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
};
use windows::Win32::UI::Input::KeyboardAndMouse::SetFocus;
use windows::Win32::UI::Controls::WM_MOUSELEAVE;
use windows::Win32::UI::WindowsAndMessaging::*;

// ---------------------------------------------------------------- logging

/// Wall clock, same format the on-screen clock uses, so a screenshot and
/// this log can be lined up against each other directly.
fn now_str() -> String {
    let t = unsafe { windows::Win32::System::SystemInformation::GetLocalTime() };
    format!(
        "{:02}:{:02}:{:02}.{:03}",
        t.wHour, t.wMinute, t.wSecond, t.wMilliseconds
    )
}

/// Where the log goes: `POLTER_HOST_LOG` if set, else
/// `<exe stem>-<pid>.log` in `log_dir()` -- `polter-host-<pid>.log` for the
/// GUI, `polter-cli-<pid>.log` for a `+action`. See `log_stem`.
///
/// **Not beside the exe any more** (task 1510): every process wrote one file
/// there and nothing deleted any of them, so the program's own folder filled
/// with logs that only grew. See `log_dir` and `start_log_sweep`.
///
/// **The pid is not decoration.** Earlier builds all wrote
/// `C:\\app\\polter-host.log`, so an older host left running on the test
/// machine appended to the same file as a new one -- and a heartbeat from the
/// old process read as proof that the new process's message loop was alive
/// while it was in fact deadlocked before ever reaching it. One file per
/// process makes that mistake impossible to make again.
/// **The turn for `POLTER_HOST_LOG`, and the one way tests redirect it.**
///
/// It lives beside `log_path` -- the only reader of that variable in the
/// process -- rather than inside a test module, because **the boundary of
/// "one at a time" follows the object, not whoever wrote about it first.**
/// The object here is a process-wide environment variable; `tabs`'
/// `test_arena` is the same rule applied to the state mutex.
///
/// # What this replaces
///
/// `tabs::deadlock_detector_tests` and `winid::invariant_floor` each had
/// their own copy of `logged`, under a comment saying the copy was
/// deliberate: sharing a helper across two `#[cfg(test)]` modules "would
/// make each module's floor depend on the other's, and a floor that can be
/// broken from somewhere else is not one".
///
/// **The independence that reasoning was protecting did not exist.** Both
/// copies set one process-wide variable, so in parallel they overwrote each
/// other's redirect -- and the one surviving trace of it is a `winid` test
/// that failed **with no `DEADLOCK` line at all**, because the log it read
/// back held a line it had never written:
///
/// ```text
/// [00:44:54.624] w? [win] state registered; 1 window(s) tracked
/// ```
///
/// A test reading somebody else's log and failing on its contents is a
/// failure in one module manufactured entirely by another -- the same shape
/// as task 189, one object along.
///
/// **The symptom went first and the defect second**, and that ordering is the
/// thing to remember: 189 made the two modules take turns, which made this
/// impossible to reproduce **while both writers were still there**. Any
/// criterion of the form "run it in parallel and see" has been green since
/// that day and says nothing. The criterion for this is static -- how many
/// files write the variable -- for exactly that reason.
#[cfg(test)]
pub(crate) mod test_log {
    use std::cell::Cell;
    use std::sync::Mutex;

    static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

    /// **Where records go while a `logged` call holds the turn.**
    ///
    /// ⚠️ **Setting `POLTER_HOST_LOG` alone does not redirect anything.** The
    /// process's `SINK` is a `OnceLock`: the log is opened once, at the first
    /// record, through whatever `log_path` said at that moment, and the
    /// handle is held from then on (task 317; see `Sink`). So `logged` only
    /// ever captured when its call happened to hold the process's first
    /// record. In a full run every later call read back an empty file, and
    /// eight tests went red there while passing alone (issue #13).
    ///
    /// So the call opens its own `Sink` -- through `Sink::direct`, the same
    /// open the product makes, with `POLTER_HOST_LOG` naming this call's file
    /// -- and `Sink::write` sends every record here while it is installed.
    /// Taken out, and so closed, before the file is read back: reading or
    /// deleting a file this process still holds open is the other face of
    /// the same defect (`d0`, which called `logged` twice with one tag and
    /// wrote its second half into a file the first call had deleted).
    static CAPTURE: Mutex<Option<super::Sink>> = Mutex::new(None);

    /// `Sink::write`'s test-only branch: `true` when the record was taken.
    pub(super) fn capture(bytes: &[u8]) -> bool {
        let guard = CAPTURE.lock().unwrap_or_else(|e| e.into_inner());
        match guard.as_ref() {
            Some(sink) => {
                use std::io::Write as _;
                if let Some(mut f) = sink.file.as_ref() {
                    let _ = f.write_all(bytes);
                }
                true
            }
            None => false,
        }
    }

    thread_local! {
        /// Whether **this thread** holds the redirect. Per-thread for the
        /// reason `tabs::test_arena` spells out: "somebody holds it" is a
        /// question that answers `true` on an unwired tree whenever another
        /// thread happens to hold it, and a floor that can pass without its
        /// subject being wired up is not a floor.
        static HAS_THE_TURN: Cell<bool> = const { Cell::new(false) };
    }

    /// For a caller's floor to assert the redirect is really in force.
    pub(crate) fn this_thread_has_the_redirect() -> bool {
        HAS_THE_TURN.with(|c| c.get())
    }

    /// Puts `POLTER_HOST_LOG` back, **whether or not `body` returned.**
    ///
    /// The copies this replaces restored it on the line after `body()`, so an
    /// assertion that failed inside the closure left the redirect in place
    /// and sent every later line in the process to a temporary file. One of
    /// them said so in a comment and worked around it by hoisting its
    /// assertions out of the closure; the other did not. **A promise made on
    /// the way out is one a panicking test cannot keep.**
    ///
    /// **That sentence was already written, twelve lines from the function
    /// that broke it.** It stands in `tabs`' `exclusive`, about clearing
    /// `CONTENDED` on the way in -- in the same module, by the same hand, and
    /// the next function down restored an environment variable on the way
    /// out. **Writing a lesson down and applying it are separate acts**, and
    /// the moment they come apart most easily is right after the writing,
    /// when it feels like the guarding is already done.
    struct Restore {
        previous: Option<String>,
        _turn: std::sync::MutexGuard<'static, ()>,
    }

    impl Drop for Restore {
        fn drop(&mut self) {
            // First, so the file is closed before anyone reads or deletes it.
            drop(CAPTURE.lock().unwrap_or_else(|e| e.into_inner()).take());
            match self.previous.take() {
                Some(p) => std::env::set_var("POLTER_HOST_LOG", p),
                None => std::env::remove_var("POLTER_HOST_LOG"),
            }
            HAS_THE_TURN.with(|c| c.set(false));
        }
    }

    /// Run `body` with the log redirected to a fresh file named for `tag`,
    /// and hand back everything written to it.
    ///
    /// The file is opened by `Sink::direct`, the product's own open, reading
    /// `POLTER_HOST_LOG` as the product does; records reach it through
    /// `Sink::write`. What differs from the product is that the sink is this
    /// call's rather than the process's -- see `CAPTURE` for why that cannot
    /// be avoided. (This used to say `log_path` is read on every call, so the
    /// variable alone redirected the log. That stopped being true with task
    /// 317's held handle, and this function went on relying on it.)
    ///
    /// **Lock order, if this is ever held with another turn**: `tabs`'
    /// `test_arena` outermost, then a module's own registry lock, then this.
    /// Today every caller is already inside the first, and nothing takes this
    /// one before those -- **which is a property of there being two callers,
    /// not a rule anything enforces**, so it is written down here.
    pub(crate) fn logged(tag: &str, body: impl FnOnce()) -> String {
        assert!(
            !this_thread_has_the_redirect(),
            "`logged` is already redirecting on this thread. Nested calls \
             would deadlock on the turn below, and a hang says nothing about \
             why -- this says it. Restructure so the inner one runs outside \
             the outer's closure."
        );
        let turn = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());

        let path = std::env::temp_dir().join(format!(
            "polter-{}-{}-{:?}.log",
            tag,
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_file(&path);

        let restore = Restore {
            previous: std::env::var("POLTER_HOST_LOG").ok(),
            _turn: turn,
        };
        std::env::set_var("POLTER_HOST_LOG", &path);
        *CAPTURE.lock().unwrap_or_else(|e| e.into_inner()) = Some(super::Sink::direct(None));
        HAS_THE_TURN.with(|c| c.set(true));

        body();

        drop(restore);
        let out = std::fs::read_to_string(&path).unwrap_or_default();
        let _ = std::fs::remove_file(&path);
        out
    }

    /// **The floor for the redirect being in force while `body` runs.**
    ///
    /// Deterministic: it does not wait for two modules to collide, it asks
    /// whether this thread is the one holding the redirect at the moment the
    /// closure runs. A mutation that drops the turn early -- the `let _ =`
    /// shape -- is red here on every run rather than on some of them.
    #[test]
    fn the_redirect_is_in_force_for_the_body_and_gone_afterwards() {
        assert!(!this_thread_has_the_redirect(), "not before");
        let mut inside = false;
        let out = logged("floor", || {
            inside = this_thread_has_the_redirect();
            // process-wide: a probe for the redirect itself, not a report
            // about a window -- no window exists in this test, and the whole
            // of its content is "the log path took".
            crate::plogf!("[floor] the shared redirect works");
        });
        assert!(inside, "the redirect was not in force inside the closure");
        assert!(!this_thread_has_the_redirect(), "and it is released after");
        assert!(
            out.contains("[floor] the shared redirect works"),
            "the redirect did not take. Log was:\n{out}"
        );
    }

    /// **And that the restore survives a panic in `body`.**
    ///
    /// This is the defect the copies had. Without it, one failing assertion
    /// inside a closure sends the rest of the process's log to a temporary
    /// file, and every later test that reads a log reads the wrong one.
    /// ⚠️ **It does not compare against a snapshot of the variable**, and
    /// the first version of it did. Sampling `POLTER_HOST_LOG` before the
    /// call reads it **outside the turn**, so in parallel it picks up
    /// whichever redirect another module happens to have in force, and the
    /// comparison then fails 24 times out of 24 while nothing is wrong:
    ///
    /// ```text
    /// assertion `left == right` failed: the redirect leaked past a panicking body
    ///   left: None
    ///  right: Some("...\\polter-deadlock-detector-21820-ThreadId(163).log")
    /// ```
    ///
    /// **The test fell into its own subject** -- one process-wide variable,
    /// two moments -- while the code under test did not: `Restore` samples
    /// `previous` *inside* the turn. What it asserts instead needs no
    /// snapshot and cannot be perturbed by another thread: after a panicking
    /// body, the variable must not still name **this** call's file. That is
    /// exactly the leak, and only this call's tag can appear in it.
    #[test]
    fn a_panic_inside_the_body_still_puts_the_variable_back() {
        let r = std::panic::catch_unwind(|| {
            logged("floor-panic", || panic!("on purpose"));
        });
        assert!(r.is_err(), "the panic must not be swallowed");
        let after = std::env::var("POLTER_HOST_LOG").unwrap_or_default();
        assert!(
            !after.contains("floor-panic"),
            "the redirect leaked past a panicking body: {after}"
        );
        assert!(!this_thread_has_the_redirect(), "and the turn was released");
    }

    /// **The redirect takes after the process has already logged** (#13).
    /// The record before the call is what pins the process's own sink; once
    /// that has happened, the environment variable alone no longer moves
    /// anything, and this is red.
    #[test]
    fn a_redirect_after_the_first_record_still_takes() {
        // process-wide: pins the process's sink before any redirect, which is
        // the whole of this test's setup.
        crate::plogf!("[floor] a record before the redirect");
        let out = logged("floor-late", || {
            // process-wide: a probe for the redirect itself.
            crate::plogf!("[floor] a record inside the redirect");
        });
        assert!(
            out.contains("[floor] a record inside the redirect"),
            "a redirect made after the first record did not take. Log was:\n{out}"
        );
    }

    /// **Two calls with the same tag each see their own records** -- the
    /// shape `d0` has, one path used twice. The first call must have closed
    /// its file before deleting it, or the second writes into a file that no
    /// longer exists.
    #[test]
    fn one_tag_used_twice_captures_both_times() {
        for n in 0..2 {
            let out = logged("floor-twice", || {
                // process-wide: a probe for the redirect itself.
                crate::plogf!("[floor] call {n}");
            });
            assert!(out.contains(&format!("[floor] call {n}")), "call {n}. Log was:\n{out}");
        }
    }
}

/// The file whose presence asks for a state dump. Deleted as it is read, so
/// one write produces exactly one dump.
fn dumpstate_path() -> Option<std::path::PathBuf> {
    Some(plugins::user_dir()?.parent()?.join("dumpstate"))
}

/// Does this process own the log file, or is it a guest in somebody else's?
///
/// **A `+action` run is a guest.** The file's own words for it: *a CLI action
/// is a terminal program*. It is started by an agent CLI or by hand, it lives
/// for one job, and the log that matters at that moment belongs to the GUI
/// instance somebody is watching.
///
/// # The defect this answers
///
/// `POLTER_HOST_LOG` pins the log to one path, and **every** invocation of
/// this exe used to begin by deleting that path and recreating it -- both
/// statements above the point where anything looks at the command line. So
/// an agent CLI started from a Polter terminal inherited the variable, handed
/// it to the `polter-host.exe +mcp` it spawned, and that child **deleted the
/// GUI's log**: 3214 lines to 284, measured, with both copies kept.
///
/// It got to delete it because every write here was then `open`/`append`/
/// `close` per line -- no handle was held, and a file with no open handle is
/// one Windows will let you remove. **A choice made for another reason is
/// what made the deletion possible.** (Task 317 later made the log a held
/// handle -- see `Sink` -- which is also what `test_log::logged` had to be
/// changed for, issue #13.)
///
/// `<exe stem>-<pid>.log` already kept instances apart. **Only the pinned
/// path was exempt -- and the person who pins it is the person debugging**,
/// which is to say the defect waited for the moment its cost was highest.
///
/// # Why the guest does not share the file either
///
/// Appending rather than deleting would be harmless to the bytes and wrong
/// anyway. `log_path` below is pinned per process for a reason written from
/// an incident: *an old process read as proof that the new process's message
/// loop was alive while it was in fact deadlocked before ever reaching it.
/// **One file per process makes that mistake impossible to make again.**"*
/// Interleaving two processes' lines into one file puts back exactly what
/// that sentence rules out -- for the reader who pinned the path in order to
/// read it.
///
/// **So a guest writes its own `<exe stem>-<pid>.log` and says so on
/// stderr**; see the `+action` branch in `main`. Without that line, "the log
/// went back to per-pid" reaches the person debugging as "the log is gone".
fn owns_the_log() -> bool {
    static OWNS: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    // Answered once: `log_path` is called on every line, and this walks argv.
    *OWNS.get_or_init(|| !cli_action_requested())
}

fn log_path() -> std::path::PathBuf {
    log_path_given(owns_the_log(), std::env::var("POLTER_HOST_LOG").ok())
}

/// The identity of one binary: SHA-256 prefix, byte size, and mtime.
///
/// **This exists because identity was being checked at the wrong moment.**
/// All day the three of us compared hashes *at the moment of transfer* --
/// and then read logs and screenshots that could not say which binary
/// produced them. A user reported two different behaviours and it turned out
/// he had opened two different snapshots out of seventeen in one directory.
///
/// Printing it here moves "which build is this?" from a recollection to a
/// reading, for us and for anyone who sends us a screenshot.
///
/// SHA-256 comes from `BCryptHash`, which Windows provides -- no new
/// dependency, and no hand-written cryptography. If it fails the line still
/// prints, with the hash marked unavailable: **a build identity that refuses
/// to print because one of its three fields is missing would be worse than
/// one that prints two.**
fn binary_identity(path: &std::path::Path) -> String {
    use windows::Win32::Security::Cryptography::{BCryptHash, BCRYPT_SHA256_ALG_HANDLE};

    let name = path
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "?".into());

    let meta = std::fs::metadata(path);
    let size = meta.as_ref().map(|m| m.len()).unwrap_or(0);
    let mtime = meta
        .as_ref()
        .ok()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs())
        .unwrap_or(0);

    let sha = match std::fs::read(path) {
        Ok(bytes) => {
            let mut out = [0u8; 32];
            let rc = unsafe { BCryptHash(BCRYPT_SHA256_ALG_HANDLE, None, &bytes, &mut out) };
            if rc.is_ok() {
                out[..8].iter().map(|b| format!("{:02x}", b)).collect()
            } else {
                "unavailable".to_string()
            }
        }
        Err(_) => "unreadable".to_string(),
    };

    format!(
        "{} sha256={} size={} mtime={}",
        name, sha, size, mtime
    )
}

/// Print the identity of everything this process is made of.
///
/// The two DLLs are looked up next to the exe, which is where
/// `LoadLibraryA` finds them: **the same resolution order, so this cannot
/// report a file the process did not load.**
/// The main loop's iteration count, published so another thread can read it.
///
/// The loop keeps its own `ticks` local; this is a copy, written every
/// iteration. **It is deliberately the same number the `[loop]` heartbeat
/// prints**, so the two lines can be compared instead of being two
/// independent stories about the same thing.
static TICKS: AtomicU64 = AtomicU64::new(0);

/// The watchdog's ping, answered by the main window procedure.
///
/// **The counter alone cannot tell the two stalls apart.** A nested modal
/// loop -- someone holding the context menu open, dragging the window -- stops
/// our loop exactly as a deadlock does, and `ticks` freezes identically. But a
/// modal loop is still `GetMessage`/`DispatchMessage`, so a *posted* message
/// is delivered; a thread blocked in a call answers nothing. Reading a number
/// can never separate them. Asking a question can.
static WD_PONG: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Posted by the watchdog to the frame window once per poll.
pub const WM_WD_PING: u32 = windows::Win32::UI::WindowsAndMessaging::WM_APP + 9;

/// Ask the person whether a pane that is busy may be closed.
///
/// ⚠️ **A posted message rather than a call, and that is the whole point.**
/// `cb_close_surface` runs on whichever thread the core called it from, and a
/// modal box has to be on the window's own thread. Putting the question in an
/// **op** would be worse still: ops are drained in a loop, and a modal box
/// runs its own message loop inside that drain. What reaches the queue is an
/// op that has already been decided.
pub const WM_ASK_CLOSE_PANE: u32 = windows::Win32::UI::WindowsAndMessaging::WM_APP + 14;

/// The keyboard's `close_tab`, carried to the window's thread to be decided
/// there. `WPARAM` is `ghostty_action_close_tab_mode_e`.
///
/// ⚠️ **Same reason as `WM_ASK_CLOSE_PANE`, and it is the fix for issue #24.**
/// This used to be queued as an op, and the op queue is the one place a
/// confirmation cannot be raised -- so `ctrl+shift+w` closed tabs with
/// running processes in them without asking, in all three modes. `+ 17` is
/// used by nothing else in this host.
pub const WM_ASK_CLOSE_TAB: u32 = windows::Win32::UI::WindowsAndMessaging::WM_APP + 17;

/// The core's `quit` (the ☰ menu's «退出», `ctrl+shift+q`, the palette),
/// carried to a window's thread to be decided there: one question if
/// anything anywhere is running, then every window (task 1551).
///
/// ⚠️ **Same reason as `WM_ASK_CLOSE_PANE`.** `quit` arrives app-targeted,
/// and the arm that used to take it shared `close_window`'s, which needs a
/// window -- so it answered "names no window; nothing closed" every time and
/// the chord did nothing. `+ 23` is used by nothing else in this host.
pub const WM_ASK_QUIT: u32 = windows::Win32::UI::WindowsAndMessaging::WM_APP + 23;

/// The config changed: the window is laid out again, and what is drawn over
/// its panes from it -- the frames, the veils, the handles' dots, the
/// dividers -- is drawn again now (#1552, #1579).
///
/// Posted rather than done in `reload::on_config_change`, because that runs
/// inside the core's `config_change`, and the layers it would redraw live in
/// the main thread's `thread_local`s. `+ 71` is used by nothing else in this
/// host.
pub const WM_CONFIG_REDRAW: u32 = windows::Win32::UI::WindowsAndMessaging::WM_APP + 71;

/// `polter-control-room-at-launch`; on when it cannot be read, its default.
fn control_room_at_launch() -> bool {
    let cfg = config_handle();
    if cfg.is_null() {
        return true;
    }
    let mut on = true;
    let key = "polter-control-room-at-launch";
    let read = unsafe { (api().config_get)(cfg, &mut on as *mut bool as *mut c_void, key.as_ptr(), key.len()) };
    !read || on
}

/// A fixed-size line builder that never allocates.
///
/// Exists only for the alarm path below. Anything that reaches for the heap is
/// unusable there; see `alarm` for why.
struct Line {
    b: [u8; Line::CAP],
    n: usize,
    /// Set when something did not fit. **Silent truncation would eat the end
    /// of the line, and the end of the alarm line is where the claim lives.**
    truncated: bool,
}

impl Line {
    /// Buffer size. Tied to the longest line this can build by the test
    /// `alarm_line_fits`, which builds that line with every number at its
    /// widest. **Adding a field to the alarm makes that test fail**, which is
    /// the whole point: the previous version had a comfortable margin and
    /// nothing connecting it to the line it had to hold.
    ///
    /// 381 bytes is the widest this line can be (seven numbers, all at
    /// `u64::MAX`, plus the timestamp and every fixed phrase); the rest is
    /// room for a phrase to grow before anyone has to think about it again.
    /// **The margin is not the safety here -- `alarm_line_fits` is.**
    ///
    /// ⚠️ It went from 320 to this when the alarm stopped printing one
    /// unnamed thread id and started printing two named ones. That is what
    /// the test is for: the field was added and this constant could not be
    /// left alone.
    const CAP: usize = 448;

    fn new() -> Self {
        Line { b: [0; Line::CAP], n: 0, truncated: false }
    }
    fn s(&mut self, t: &str) {
        for &c in t.as_bytes() {
            if self.n < self.b.len() {
                self.b[self.n] = c;
                self.n += 1;
            } else {
                self.truncated = true;
            }
        }
    }
    fn u(&mut self, mut v: u64) {
        if v == 0 {
            return self.s("0");
        }
        let mut d = [0u8; 20];
        let mut i = 0;
        while v > 0 {
            d[i] = b'0' + (v % 10) as u8;
            v /= 10;
            i += 1;
        }
        while i > 0 {
            i -= 1;
            if self.n < self.b.len() {
                self.b[self.n] = d[i];
                self.n += 1;
            } else {
                self.truncated = true;
            }
        }
    }
    /// Replace the tail with a visible notice that the line was cut.
    ///
    /// **Appending could not work, and it looked like it did.** `s` writes
    /// only while there is room, so on the one path that calls this -- a line
    /// that has already filled the buffer -- the previous `l.s("[TRUNCATED]")`
    /// wrote nothing whatever. The newline had gone the same way, so the cut
    /// line ran on into whatever the next writer put in the file, and the
    /// reader was left with neither the end of the claim nor any sign that it
    /// was missing. The tail is the one place there is room by construction.
    fn mark_truncated(&mut self) {
        const MARK: &[u8] = b"..[TRUNCATED]\n";
        let end = self.n.min(self.b.len());
        let start = end.saturating_sub(MARK.len());
        self.b[start..end].copy_from_slice(&MARK[..end - start]);
    }

    /// Two digits, so a timestamp reads like the ones `log_line` writes.
    fn u2(&mut self, v: u64) {
        if v < 10 {
            self.s("0");
        }
        self.u(v);
    }
}

/// Write one line for the watchdog. **Does no stdout.**
///
/// `log_line` starts with `println!`, which takes Rust's global stdout lock,
/// and the main thread uses the same function. If the main thread is stuck
/// inside a stdout write -- redirected into a pipe whose reader has stopped,
/// which is how this process is run on the test machine -- it holds that lock,
/// and a watchdog that called `log_line` would block on its own `println!`.
/// That is a third meaning for "no `[wd]` lines", and the worst one: the
/// watchdog gagged by the very stall it exists to report.
///
/// ⚠️ **This still allocates** (`format!` at every call site, `now_str`, and
/// the path conversion inside `open`), so it is fine for the healthy cadence
/// and unusable for the alarm. The alarm uses `alarm` below.
fn wd_log(msg: &str) {
    // One buffer, newline included, for the reason `log_line` sets out: a
    // record written in two writes is a record the core's log can be spliced
    // into. The watchdog's lines are the ones read when everything else has
    // stopped saying anything, so a torn `[wd]` line is the worst one to have.
    let line = format!("[{}] {msg}\n", now_str());
    // The same held handle every other record goes through. ⚠️ **This one
    // mattered most**: the watchdog's own "I could not open my alarm handle"
    // notice went through here, so the report of the defect was swallowed by
    // the defect.
    sink().write(line.as_bytes());
}

/// Write the alarm line **without allocating anything**.
///
/// **The path that only runs when something is wrong is the path that gets to
/// be wrong**, and this one had a specific way to be wrong: the alarm fires
/// when the main thread is not running, and one reason a thread stops running
/// is that it holds the process heap lock. Every obvious way to build this
/// line -- `format!`, `now_str`, even `OpenOptions::open` converting the path
/// -- wants the heap. The watchdog would then block in the allocator instead
/// of reporting, and **its silence is exactly how "the watchdog is broken"
/// reads.** So: the handle is opened once while things are healthy and kept,
/// the digits are written by hand, and the timestamp comes from a struct the
/// kernel fills in.
fn alarm(f: &std::fs::File, line: &Line) {
    use std::io::Write as _;
    let _ = (&mut { f }).write_all(&line.b[..line.n]);
}

/// Build the "main thread blocked" line. Allocation-free, and shared with the
/// test that pins it against `Line::CAP`.
///
/// # Why there are two thread ids and why neither is called `tid`
///
/// ⚠️ **This line used to end `tid=N`, and `N` was the watchdog's own.** The
/// reader of this line is, always, somebody about to suspend a thread and take
/// its stack -- that is what the line is for -- and the number handed to them
/// was the one thread in the process guaranteed *not* to be stuck. The stack
/// that came back was this watchdog asleep in its poll (`sleep` on top,
/// `thread_start` at the bottom, `Instant::now` in the middle: four symbols
/// that all agree, and all about the wrong thread). It was read as "the main
/// thread is not stuck where we thought", and that conclusion was published.
///
/// **A wrong identifier does not look wrong.** It resolves, it symbolises, it
/// produces a plausible stack. So the fix is not a better number in the same
/// unnamed slot: both ids are printed, each says which thread it is, and the
/// line says what to do with them. `blocked_tid` is the thread that has
/// stopped answering; `wd_tid` is this watchdog, and it is running by
/// definition -- if it were not, there would be no line.
fn blocked_line(
    pid: u64,
    secs: u64,
    ticks: u64,
    seq: u64,
    pong: u64,
    blocked_tid: u64,
    wd_tid: u64,
) -> Line {
    let mut l = Line::new();
    stamp_into(&mut l);
    l.s("[wd] pid=");
    l.u(pid);
    l.s(" MAIN THREAD BLOCKED ");
    l.u(secs);
    l.s("s: ticks frozen at ");
    l.u(ticks);
    l.s(", ping ");
    l.u(seq);
    l.s(" UNANSWERED (last answered ");
    l.u(pong);
    l.s("), blocked_tid=");
    l.u(blocked_tid);
    l.s(" wd_tid=");
    l.u(wd_tid);
    l.s(" -- take the stack from blocked_tid; wd_tid is this watchdog");
    l.s(" and is never the stuck one. Nothing on this line was allocated\n");
    l
}

/// Local time into a `Line`, allocation-free.
fn stamp_into(line: &mut Line) {
    use windows::Win32::System::SystemInformation::GetLocalTime;
    let t = unsafe { GetLocalTime() };
    line.s("[");
    line.u2(t.wHour as u64);
    line.s(":");
    line.u2(t.wMinute as u64);
    line.s(":");
    line.u2(t.wSecond as u64);
    line.s("] ");
}

/// Watch the main thread from a thread that cannot be blocked by it.
///
/// **Why this exists, stated as what the existing probe cannot see.** The
/// `[state]` sentinel in `tabs.rs` reports a lock that was contended for five
/// seconds. That makes it a lock-contention detector, not a liveness detector,
/// and it is blind to three deaths: one somewhere other than the lock, one
/// that dies *holding* the lock, and a single-threaded stall where nothing
/// calls `state()` again -- and that last one is exactly the case in which it
/// can never emit a line.
///
/// ⚠️ **What silence here does and does not mean, in three separate claims,
/// because merging them is how the last version of this comment came to say
/// something false.**
///
///  1. **Measured.** Nothing on this thread writes to stdout, and the alarm
///     branch contains no allocating call. `windows/tools/watchdog-alarm-path.py`
///     checks both and fails its own canaries first, so this is a reading.
///  2. The alarm line is built in a stack buffer with a handle opened in
///     advance. The claim that buys is exactly the one the checker prints,
///     copied rather than restated because restating it is how it grew:
///     `NOT CHECKED: whether that branch can allocate indirectly -- names only`.
///  3. **Unverified.** That the watchdog still speaks while the main thread is
///     stuck inside a stdout write, or is holding the process heap lock, has
///     never been demonstrated. Producing that state on purpose needs a stuck
///     pipe reader we have no reliable way to arrange. **It stays unverified
///     until someone measures it, not until someone finds the argument
///     convincing.**
///
/// Every line carries the pid, because the log path can be pinned with
/// `POLTER_HOST_LOG` and then two processes write one file: two agreeing
/// readings out of one wrong process is a shape that has caught us already.
fn start_watchdog() {
    use windows::Win32::System::Threading::{GetCurrentProcessId, GetCurrentThreadId};
    use windows::Win32::UI::WindowsAndMessaging::PostMessageW;

    const POLL: std::time::Duration = std::time::Duration::from_secs(2);
    // Two polls, so one slow iteration is not called a stall.
    const STALL_AFTER: std::time::Duration = std::time::Duration::from_secs(4);
    const HEARTBEAT: std::time::Duration = std::time::Duration::from_secs(60);

    let main_tid = unsafe { GetCurrentThreadId() };
    let pid = unsafe { GetCurrentProcessId() };

    let spawned = std::thread::Builder::new()
        .name("polter-watchdog".into())
        .spawn(move || {
            let tid = unsafe { GetCurrentThreadId() };
            // **The one the whole process writes through**, rather than a
            // fourth handle of its own. It is already open by now and it is
            // held, which is what the comment below has always asked for --
            // the alarm path must not open anything, because the moment it
            // runs is the moment opening things is least likely to work.
            //
            // It also ends the case task 317 measured, where this open failed
            // and the notice below could not be written either.
            let alarm_file = sink().file.as_ref();
            if alarm_file.is_none() {
                wd_log("[wd] could not open the alarm handle; the BLOCKED line \
                        will be unavailable this run");
            }
            wd_log(&format!(
                "[wd] pid={pid} wd_tid={tid} up, watching main_tid={main_tid}, \
                 poll={}s stall_after={}s",
                POLL.as_secs(),
                STALL_AFTER.as_secs()
            ));

            let mut seq: u64 = 0;
            let mut last_ticks = TICKS.load(Ordering::Relaxed);
            crate::name_this_thread("polter-watchdog");
            let mut last_progress = std::time::Instant::now();
            let mut last_heartbeat = std::time::Instant::now();
            let mut announced = false;

            loop {
                // Ask before waiting, so the answer has the whole poll to
                // arrive.
                seq += 1;
                let frame = crate::frame_hwnd_cached();
                if !frame.0.is_null() {
                    let _ = unsafe {
                        PostMessageW(Some(frame), WM_WD_PING, WPARAM(seq as usize), LPARAM(0))
                    };
                }
                std::thread::sleep(POLL);

                let ticks = TICKS.load(Ordering::Relaxed);
                let pong = WD_PONG.load(Ordering::Relaxed);

                if ticks != last_ticks {
                    if announced {
                        wd_log(&format!(
                            "[wd] pid={pid} resumed after {:.1}s, ticks={ticks}",
                            last_progress.elapsed().as_secs_f64()
                        ));
                        announced = false;
                    }
                    last_ticks = ticks;
                    last_progress = std::time::Instant::now();
                } else if last_progress.elapsed() >= STALL_AFTER {
                    // **Said every poll, on purpose.** A stall announced once
                    // and then quiet is indistinguishable from a stall that
                    // took the process with it; a line every two seconds says
                    // which, and the growing number is the reading.
                    announced = true;
                    if pong == seq {
                        let stalled = last_progress.elapsed().as_secs_f64();
                        wd_log(&format!(
                            "[wd] pid={pid} PUMP BUSY {stalled:.1}s: ticks frozen at \
                             {ticks}, ping {seq} ANSWERED -- a nested modal loop \
                             (menu, window move/size) is dispatching. Not a fault."
                        ));
                    } else if let Some(f) = alarm_file.as_ref() {
                        // **Not `format!`.** See `alarm`: this branch runs
                        // exactly when the main thread is not running, and one
                        // way for a thread to stop running is holding the heap
                        // lock -- which would park the watchdog in the
                        // allocator and produce silence instead of a report.
                        let mut l = blocked_line(
                            pid as u64,
                            last_progress.elapsed().as_secs(),
                            ticks,
                            seq,
                            pong,
                            // **The thread that stopped, not the one noticing
                            // it.** `main_tid` is read on the main thread
                            // before this closure exists; `tid` below is read
                            // inside it and is this watchdog's. Handing the
                            // second one to a reader who is about to suspend a
                            // thread is how a stack of `sleep` came to be read
                            // as the main thread's.
                            main_tid as u64,
                            tid as u64,
                        );
                        if l.truncated {
                            // **Cannot grow the buffer here, and appending was
                            // not a notice.** A full line is full: `s` writes
                            // nothing more, so the old `l.s("[TRUNCATED]")`
                            // was itself discarded -- and with the newline
                            // gone too, the cut line ran into whatever the
                            // next writer put there. The marker overwrites the
                            // tail instead, which is the one place there is
                            // room by construction.
                            l.mark_truncated();
                        }
                        alarm(f, &l);
                    }
                    last_heartbeat = std::time::Instant::now();
                }

                if last_heartbeat.elapsed() >= HEARTBEAT {
                    last_heartbeat = std::time::Instant::now();
                    wd_log(&format!(
                        "[wd] pid={pid} watching, ticks={ticks} pong={pong}"
                    ));
                }
            }
        });

    if let Err(e) = spawned {
        // **Loud, because the alternative is a log with no `[wd]` lines that
        // reads exactly like a healthy run.**
        logf!("[wd] FAILED to start the watchdog: {e:?} -- no liveness data this run");
    }
}

// ------------------------------------------------ are these two a pair?

/// The commit this host was built from, or empty when git could not say.
/// Stamped by `build.rs`.
pub const HOST_COMMIT: &str = env!("POLTER_HOST_COMMIT");
/// `"1"` when the host's tree had uncommitted changes at build time.
pub const HOST_DIRTY: &str = env!("POLTER_HOST_DIRTY");

/// The core's own fallback when git was unavailable to *it*
/// (`src/build/Config.zig`). It is a real-looking hex string and means
/// "unknown", so it must never take part in a comparison.
const CORE_UNKNOWN: &str = "0000000";

/// What the version string the core reports says about which tree it came
/// from, or `None`.
///
/// The core reports something like `1.3.2-HEAD-+1fe09f51b`: a semantic
/// version whose build metadata is the short commit. **This parses somebody
/// else's format**, which is the one genuinely fragile step in this check --
/// so every way of failing lands in `None`, and `None` is neither a match nor
/// a mismatch.
fn core_commit(version: &str) -> Option<&str> {
    // Build metadata is everything after the last `+`, by SemVer.
    let tail = version.rsplit_once('+')?.1;
    if tail.is_empty() || tail == CORE_UNKNOWN {
        return None;
    }
    if !tail.chars().all(|c| c.is_ascii_hexdigit()) || tail.len() < 4 || tail.len() > 40 {
        return None;
    }
    Some(tail)
}

#[cfg(test)]
mod sentinel_tests {
    use super::*;

    /// **The half `windows/tools/unknown-commit-sentinel-agrees.py` cannot
    /// see.**
    ///
    /// That gate checks the two languages write the same sentinel, and that
    /// the value is one no real commit can be. Both can hold while this is
    /// broken: **delete the `tail == CORE_UNKNOWN` clause above and
    /// `0000000` becomes seven hex digits**, parses as an ordinary
    /// abbreviated hash, and a build that said "I do not know my commit" is
    /// read as claiming one -- which raises `MISMATCH` on a matched pair, the
    /// outcome `log_pairing`'s comment exists to rule out.
    ///
    /// ⚠️ **This runs only on Windows**, so on the machine where a merge
    /// happens the gate is what there is. Same split as task 203, said out
    /// loud rather than assumed away.
    #[test]
    fn the_sentinel_is_never_read_as_a_commit() {
        assert!(
            core_commit(&format!("1.3.2-dev+{CORE_UNKNOWN}")).is_none(),
            "the absence marker parsed as a commit"
        );
        // **The rejection is by value, not by shape**, and that is why the
        // two sides only have to agree rather than agree on something
        // hex-shaped: change both to a ten-digit form and this still holds.
        assert!(core_commit("1.3.2-dev+0000000000").is_some());
        // A real abbreviated hash still comes through, or the check above
        // would be passing because nothing parses.
        assert_eq!(core_commit("1.3.2-dev+721d7f0"), Some("721d7f0"));
    }
}

/// Do two abbreviated hashes name the same commit?
///
/// **A prefix comparison, and not out of laziness.** Both sides abbreviate
/// with git's own rule, which lengthens as a repository grows, so the two
/// stamps can legitimately differ in length while naming one commit.
/// Comparing them as equal strings would report a mismatch for a reason that
/// has nothing to do with the question -- and a false alarm here costs the
/// whole line, because a line that cries wolf is a line that gets skipped.
fn same_commit(a: &str, b: &str) -> bool {
    let n = a.len().min(b.len());
    n >= 4 && a[..n].eq_ignore_ascii_case(&b[..n])
}

/// Why the pairing could not be checked, said in the direction it happened.
///
/// # The sentence this replaces said the opposite of the truth
///
/// It was `"{which} reports a commit this build can read"`, with `which`
/// naming **the side that had failed**:
///
/// ```text
/// [build] cannot tell whether …: ghostty-internal.dll reports a commit this
///         build can read (core version string was "1.3.2-dev+0000000").
/// ```
///
/// `0000000` is the sentinel for *no commit*, so that line named the one side
/// that had not reported a readable commit and said it had. The verdict on
/// the next line (`It is 'not checked'`) was right, so **nothing downstream
/// was wrong -- and a person reading this line goes looking somewhere else**,
/// which costs more than a wrong verdict would, because a wrong verdict gets
/// argued with.
///
/// **`"neither side"` was correct by accident**: a negative subject under an
/// affirmative verb comes out true, so the branch that read properly was the
/// one nobody would have suspected, and checking only the reported branch
/// would have left the third alone. All three are spelled out here for that
/// reason.
///
/// # The two failures are not the same failure
///
/// The host's commit is **absent** -- `POLTER_HOST_COMMIT` was empty when it
/// was compiled, so nothing was embedded. The core's is **unreadable** --
/// there is a version string and `core_commit` could not get a commit out of
/// it, whether because it carries the `0000000` sentinel or is malformed. A
/// single phrase for both would send the reader to the wrong build.
///
/// ⚠️ This is one of the paths the comment on `log_pairing` calls the ones
/// most likely to rot unnoticed: it runs only when something is already
/// unusual, so nobody reads it on an ordinary day.
fn unknown_pairing_reason(host_missing: bool, core_readable: bool) -> &'static str {
    match (host_missing, core_readable) {
        // Both halves negative, and said as negatives: "neither side carries a
        // commit" read correctly only by the accident of a negative subject
        // under an affirmative verb, and the test asking for "no commit" was
        // red from the day it was written (issue #14).
        (true, false) => {
            "neither side can be compared: the host carries no commit, and \
             ghostty-internal.dll's version string carries none this build can read"
        }
        (true, true) => {
            "the host carries no commit at all -- it was built without one embedded"
        }
        (false, false) => {
            "ghostty-internal.dll's version string carries no commit this build can read"
        }
        // Both sides readable is a comparison, not an unknown; it is handled
        // by the arms above this one and cannot arrive here.
        (false, true) => "neither side could be compared, which should not be possible",
    }
}

#[cfg(test)]
mod pairing_wording_tests {
    use super::*;

    /// **All three reachable branches, because only one of them was right.**
    ///
    /// The failure this pins is not a wrong verdict, it is a true-sounding
    /// sentence pointing at the wrong build -- so the assertion is on the
    /// direction of the verb, not on the presence of a word.
    #[test]
    fn the_reason_names_the_side_that_failed_and_says_it_failed() {
        let host_only = unknown_pairing_reason(true, true);
        assert!(host_only.contains("host"), "{host_only}");
        assert!(
            host_only.contains("no commit"),
            "the host is the side without a commit, so the verb has to be \
             negative: {host_only}"
        );
        assert!(!host_only.contains("ghostty-internal.dll"), "{host_only}");

        let core_only = unknown_pairing_reason(false, false);
        assert!(core_only.contains("ghostty-internal.dll"), "{core_only}");
        assert!(
            core_only.contains("no commit"),
            "this is the branch that shipped reading `ghostty-internal.dll \
             reports a commit this build can read` while it reported none: \
             {core_only}"
        );

        let neither = unknown_pairing_reason(true, false);
        assert!(neither.contains("neither side"), "{neither}");
        assert!(
            neither.contains("no commit"),
            "correct before this change only because a negative subject under \
             an affirmative verb comes out true: {neither}"
        );
    }

    /// The two failures must not be described the same way: one build has no
    /// commit embedded, the other has a version string nothing can read, and
    /// they send a reader to different places.
    #[test]
    fn the_two_sides_fail_for_reasons_that_read_differently() {
        assert_ne!(
            unknown_pairing_reason(true, true),
            unknown_pairing_reason(false, false)
        );
    }

    /// **The real artifacts, not a fixture.** `0000000` is the sentinel W1's
    /// deliberately-unknown build carries, and it is what put the wrong
    /// sentence on the screen.
    #[test]
    fn the_sentinel_version_string_lands_in_the_core_branch() {
        assert!(core_commit("1.3.2-dev+0000000").is_none());
        assert_eq!(
            unknown_pairing_reason(false, core_commit("1.3.2-dev+0000000").is_some()),
            unknown_pairing_reason(false, false)
        );
    }
}

/// **Say whether the host and the core it just loaded are a pair.**
///
/// # Why this is a verdict and not two more facts
///
/// `[build]` already prints sha, size and mtime for all three binaries, and
/// on the day this mattered **all of that was in the log and nobody compared
/// it**. A `ghostty-internal.dll` twenty-one hours older than the host had
/// been in front of us the whole time. So the missing thing was never data;
/// printing two more hashes would have changed nothing. **The missing thing
/// was a judgement, made by the machine, once, out loud.**
///
/// # Why sha and mtime cannot answer this
///
/// A file's own hash says "this is that file". It does not say "this file and
/// that other one were built together" -- two individually correct binaries
/// from builds a day apart both hash correctly. `mtime` is weaker still:
/// copying changes it, and release builds here are not reproducible, so equal
/// sources do not imply equal hashes in either direction.
///
/// # Three outcomes, and the third is not a quiet version of the first
///
/// Unknown is its own answer. It must not read as agreement (two absences
/// comparing equal would manufacture one) **and it must not read as
/// disagreement** (a format this cannot parse would then raise an alarm on a
/// perfectly matched pair, and the alarm would be believed once and ignored
/// thereafter).
fn log_pairing(core_version: &str) {
    let dirty = HOST_DIRTY == "1";
    match (HOST_COMMIT.is_empty(), core_commit(core_version)) {
        (false, Some(core)) if same_commit(HOST_COMMIT, core) => {
            // process-wide: which build this process is, not a fact about any
            // one window
            plogf!(
                "[build] host and ghostty-internal.dll are a pair (both from {HOST_COMMIT})"
            );
            if dirty {
                // process-wide: as above
                plogf!(
                    "[build] but the host was built from a tree with uncommitted changes, so \
                     the same commit does not mean the same source. (The core carries no such \
                     flag, so nothing here can say whether its tree was clean.)"
                );
            }
        }

        (false, Some(core)) => {
            // process-wide: as above
            plogf!(
                "[build] MISMATCH: the host was built from {}{}, ghostty-internal.dll from {}.",
                HOST_COMMIT,
                if dirty { " (dirty)" } else { "" },
                core
            );
            // process-wide: as above
            plogf!(
                "[build] These are different trees. Anything added to the core after {core} is \
                 not in this process."
            );
            // **The line this whole check exists for.**
            //
            // Without it the reading stops at "the versions differ", which is
            // a tidy fact nobody acts on. What actually happened is that a
            // feature present in the source behaved exactly like a feature
            // nobody had written -- and the person looking at it went hunting
            // in the wrong place. The failure is silent by construction: an
            // action the core does not recognise is declined, and a declined
            // action is indistinguishable from an absent one.
            //
            // process-wide: as above
            plogf!(
                "[build] It will not fail loudly: an action the core does not know is declined \
                 in silence, so a feature written after {core} looks exactly like a feature \
                 nobody ever wrote."
            );
        }

        (host_missing, parsed) => {
            // process-wide: as above
            plogf!(
                "[build] cannot tell whether the host and ghostty-internal.dll are a pair: \
                 {} (core version string was {:?}).",
                unknown_pairing_reason(host_missing, parsed.is_some()),
                core_version
            );
            // process-wide: as above
            plogf!("[build] This is not agreement, and it is not disagreement. It is 'not checked'.");
        }
    }
}

fn log_build_identity() {
    // **A known answer, because three matching hashes prove nothing on their
    // own.** The cross-implementation check we have been relying on -- these
    // three values also computed on the build machine, by a different SHA-256
    // -- is the stronger floor of the two, but it needs both sides present.
    // This one works when only the log is in front of you, which is the
    // situation this whole line exists for: a hash that silently returned a
    // constant would read exactly like a real one, and "all three lines look
    // like hashes" is not evidence that any of them is.
    {
        const EMPTY_SHA256_PREFIX: &str = "e3b0c44298fc1c14";
        use windows::Win32::Security::Cryptography::{BCryptHash, BCRYPT_SHA256_ALG_HANDLE};
        let mut out = [0u8; 32];
        let rc = unsafe { BCryptHash(BCRYPT_SHA256_ALG_HANDLE, None, &[], &mut out) };
        let got: String = out[..8].iter().map(|b| format!("{:02x}", b)).collect();
        logf!(
            "[build] sha256 self-test: \"\" -> {} (want {}) {}",
            got,
            EMPTY_SHA256_PREFIX,
            if rc.is_ok() && got == EMPTY_SHA256_PREFIX {
                "ok"
            } else {
                "MISMATCH -- treat every hash below as unverified"
            }
        );
    }

    let Ok(exe) = std::env::current_exe() else {
        logf!("[build] current_exe() failed; no identity available");
        return;
    };
    logf!("[build] {}", binary_identity(&exe));
    for dll in ["ghostty-internal.dll", "ghostty-vt.dll"] {
        logf!("[build] {}", binary_identity(&exe.with_file_name(dll)));
    }
}

/// The one handle everything in this process writes its log through.
///
/// # Why this is held rather than opened per line
///
/// It used to be a `std::fs::OpenOptions::append` per record, in three
/// separate places (`log_line`, `wd_log`, and the watchdog's alarm handle),
/// and task 317 is what that cost. Pin `POLTER_HOST_LOG` at a file and
/// redirect the shell onto the same file, and **every one of those opens
/// fails** -- and each of them was written as `if let Ok(..)`, so the failure
/// was three separate silences. The reading off the machine: 130 lines in the
/// log, **not one of them the host's**, and nothing anywhere saying why.
///
/// ⚠️ **The most complete illustration of that defect is in this file
/// already**: the watchdog notices when it cannot open its alarm handle and
/// says so with `wd_log` -- which opens the same file the same way. **The
/// sentence "I could not open my alarm handle" was itself swallowed by the
/// thing it was reporting.**
///
/// # What holding it buys, and what it must not cost
///
/// **Nothing is buffered on this side.** The handle is opened for append and
/// written with one `write_all` per record, so when that call returns the
/// bytes are the kernel's. A process killed with `taskkill` between two
/// records loses nothing that was written -- which is the property the
/// per-line reopen was there for, kept rather than traded away.
///
/// **And no lock.** `OnceLock` after initialisation is an atomic load; the
/// watchdog never waits on anything here. That is not a nicety: the alarm
/// exists to report that the main thread has stopped, and one reason a thread
/// stops is that it holds a lock -- so a watchdog that waits on a lock is
/// silent in exactly the case it was built for. The same argument is written
/// out at `alarm`, which has always opened its handle early and kept it. This
/// makes the rest of the file agree with it.
struct Sink {
    /// `None` when nothing could be opened at all. Everything below still
    /// runs; the records simply have nowhere to go, and `origin` says so.
    file: Option<std::fs::File>,

    /// Where the records are actually going, in words, for the line that
    /// announces it. A reader who cannot find the host's records needs to be
    /// told which file to look in, not left to work it out.
    origin: &'static str,

    /// The OS error from the direct open, when it failed.
    ///
    /// ⚠️ **This is the reading task 317 did not have.** The old code was
    /// `let Ok(file) = file else` and `if let Ok(mut f)`, so the error was
    /// discarded on every one of the three paths. "It could not be opened"
    /// and "it could not be opened, because 32" are different facts, and only
    /// the second one names a cause. Kept even when the rescue below
    /// succeeds, because a rescue that works does not tell anybody what it
    /// was rescuing from.
    open_error: Option<i32>,
}

impl Sink {
    fn write(&self, bytes: &[u8]) {
        use std::io::Write as _;
        // Tests only: while `test_log::logged` holds the turn, every record
        // goes to the file it opened for that call. See `test_log::CAPTURE`
        // for why this seam has to exist. The product build has no such
        // branch -- and so keeps the property the comment on `Sink` insists
        // on, that writing a record takes no lock.
        #[cfg(test)]
        if test_log::capture(bytes) {
            return;
        }
        if let Some(mut f) = self.file.as_ref() {
            let _ = f.write_all(bytes);
        }
    }
}

static SINK: std::sync::OnceLock<Sink> = std::sync::OnceLock::new();

/// The sink, opening the log directly if nothing has installed one yet.
///
/// **The fallback matters for ordering.** `install_log_sink` runs before the
/// first record of a normal start, but anything that logs before it must
/// still be able to; this keeps that path working and it is the ordinary
/// case, where opening the log directly is exactly right.
fn sink() -> &'static Sink {
    SINK.get_or_init(|| Sink::direct(None))
}

impl Sink {
    /// Open the log for append, and fall back to the per-pid sidecar.
    ///
    /// `rescue` is a handle this process was *given* that already names the
    /// log file -- see `adopt_std_handles`. It is used only when the direct
    /// open fails, and it is the whole of the repair for the case task 317
    /// measured.
    fn direct(rescue: Option<windows::Win32::Foundation::HANDLE>) -> Sink {
        let err = match std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(log_path())
        {
            Ok(f) => {
                return Sink { file: Some(f), origin: "the log file", open_error: None };
            }
            Err(e) => e.raw_os_error(),
        };

        // **The handle we were handed is a handle to this very file**, so
        // there is nothing to open: whoever started us already has it open,
        // which is the most likely reason the open above failed. Using it
        // needs one thing done first -- see `rescue_handle`.
        if let Some(h) = rescue {
            if let Some(f) = rescue_handle(h) {
                return Sink {
                    file: Some(f),
                    origin: "the log file, through the handle we were given                              (the file could not be opened a second time)",
                    open_error: err,
                };
            }
        }

        // **The sidecar, and it is chosen because it has been read.** When
        // the log could not be opened at all, this is the file the machine's
        // verdict came back in -- so it is a channel measured to work in this
        // exact case rather than one believed to.
        let name = format!("{}-stdio-{}.log", log_stem(), std::process::id());
        let side = Some(log_dir().join(name));
        if let Some(path) = side {
            if let Ok(f) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
                return Sink {
                    file: Some(f),
                    origin: "the per-pid stdio sidecar; the log file could not be opened",
                    open_error: err,
                };
            }
        }

        Sink { file: None, origin: "nowhere; nothing could be opened", open_error: err }
    }
}

/// Turn a handle this process was given into one the log may be written
/// through.
///
/// **Two steps, and the second one is the difference between this and the
/// defect it repairs.**
///
///   1. Duplicate it, so closing ours later cannot take away the stdout the
///      core is writing through.
///   2. ⚠️ **Move the file pointer to the end.** A handle handed over by a
///      shell's `>` carries its own pointer, starting at 0 -- writing through
///      it as it stands is precisely task 298's defect, the one where ~100 of
///      500 host records ceased to exist. Moved to the end once, and then
///      **every writer shares one pointer**, so nothing can land on top of
///      anything: that is stronger than two append handles, not weaker.
fn rescue_handle(h: windows::Win32::Foundation::HANDLE) -> Option<std::fs::File> {
    use std::os::windows::io::FromRawHandle as _;
    use windows::Win32::Foundation::{DuplicateHandle, DUPLICATE_SAME_ACCESS, HANDLE};
    use windows::Win32::Storage::FileSystem::{SetFilePointerEx, FILE_END};
    use windows::Win32::System::Threading::GetCurrentProcess;

    let me = unsafe { GetCurrentProcess() };
    let mut dup = HANDLE::default();
    unsafe { DuplicateHandle(me, h, me, &mut dup, 0, false, DUPLICATE_SAME_ACCESS) }.ok()?;

    if unsafe { SetFilePointerEx(dup, 0, None, FILE_END) }.is_err() {
        // Refused rather than used: writing through a pointer we could not
        // move is the overwriting defect, and half a repair here is worse
        // than none because the log would look healthy while losing records.
        let _ = unsafe { windows::Win32::Foundation::CloseHandle(dup) };
        return None;
    }

    Some(unsafe { std::fs::File::from_raw_handle(dup.0 as *mut std::ffi::c_void) })
}

pub fn log_line(msg: &str) {
    // **The newline is part of the record, not a second write.**
    //
    // `writeln!(f, "{s}")` reads as one line and is not one write: `fmt::write`
    // walks the format pieces and hands each to its own `write_all`, so an
    // unbuffered `File` receives the text and then a lone `"\n"`. Measured, on
    // a `Write` that counts its calls: two.
    //
    // That gap is where libghostty's log lands. Both writers append -- every
    // write goes to the end of the file as one operation, so nothing is ever
    // overwritten -- and the core's line arriving between the text and the
    // newline is exactly this, off the test machine:
    //
    //     w1 [action] config_changeinfo(generic_renderer): [rsz] ...
    //
    // A record built with its own newline and handed over in one `write_all`
    // cannot be interrupted, because there is nothing to interrupt.
    // `alarm` below has been this shape all along, for the unrelated reason
    // that it may not allocate.
    // **The pid, when the file is shared** (task 1510): a one-shot `+action`
    // writes the day's file together with every other one, and a record that
    // does not say whose it is would bring back the mistake one file per
    // process was for. See `log_file_name`.
    let s = if log_is_shared() {
        format!("[{}] p{} {}\n", now_str(), std::process::id(), msg)
    } else {
        format!("[{}] {}\n", now_str(), msg)
    };
    // **The file is the only copy, and it always was the one we trust**: it is
    // flushed on every line and it is the artifact that leaves the machine.
    // There used to be a `println!` here as well. It went with the console
    // window (see the `windows_subsystem` note at the top of this file), and
    // it took two hazards with it: Rust's global stdout lock, which the
    // watchdog must never be able to block on (`wd_log`), and a banner
    // printed onto the stdout that a `+mcp` server speaks its protocol over.
    // **One handle, held; see `Sink`.** This used to open the file per line,
    // which is what made task 317's failure total and silent: the open failed
    // every time and the `if let Ok` said nothing. Nothing is buffered here,
    // so the property the reopen was for -- a killed process loses no record
    // that was written -- is kept.
    sink().write(s.as_bytes());
}

#[macro_export]
macro_rules! logf {
    ($($a:tt)*) => { $crate::log_line(&format!($($a)*)) };
}

// ------------------------------------------------------------ global state

static APP: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
/// The config the app was built with. Kept because the settings UI asks it for
/// diagnostics, and `ghostty_config_get_diagnostic` takes the handle.
static CONFIG: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
static API: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
static HWND_G: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
static CELL_W: AtomicU32 = AtomicU32::new(0);
static CELL_H: AtomicU32 = AtomicU32::new(0);
/// Whether `app_tick` is running, so the modal ticker never re-enters it.
static IN_TICK: AtomicBool = AtomicBool::new(false);

/// Run the core's tick, unless it is already running further up this stack.
///
/// That happens when something the core called back into opens a box of its
/// own: the box's loop dispatches the modal ticker, and the core is not
/// re-entrant. The box then stalls the core, as every box did before.
fn tick_core(api: &Api, app: *mut c_void) -> bool {
    if IN_TICK.swap(true, Ordering::AcqRel) {
        return false;
    }
    unsafe { (api.app_tick)(app) };
    IN_TICK.store(false, Ordering::Release);
    true
}

/// Whether `core_quitting` has run, so the two ways out do it once.
static QUIT_WRITTEN: AtomicBool = AtomicBool::new(false);

/// The process is leaving (task 2086): each terminal writes down its last
/// screenful and scrollback, which closing it would have and which this
/// host never does on the way out -- the core is not freed, so its
/// terminals are not closed. Once, from the first of the two ways out: the
/// main loop ending, and the session ending (`WM_ENDSESSION`). Not from
/// inside a tick: the core is not re-entrant, and a session ending in the
/// middle of one is said instead of risked.
fn core_quitting(why: &str) {
    let app = APP.load(Ordering::Acquire);
    if app.is_null() || QUIT_WRITTEN.swap(true, Ordering::AcqRel) {
        return;
    }
    if IN_TICK.load(Ordering::Acquire) {
        // process-wide: about the process leaving, not a window
        plogf!("[main] quitting ({why}) inside a tick; the terminals' last screenfuls are not written down");
        return;
    }
    // process-wide: about the process leaving, not a window
    plogf!("[main] quitting ({why}): the terminals write down their last screenful and scrollback");
    unsafe { (api().app_quitting)(app) };
}

/// How often the modal ticker looks, in ms. The main loop goes round every
/// 8 ms, so a period this long that saw no turn of it is not a slow turn.
const MODAL_TICK_MS: u32 = 50;

/// **The core keeps being ticked while a modal loop holds the main loop**
/// (task 1671).
///
/// `app_tick` is called from the main loop and nowhere else, and a modal loop
/// -- a TaskDialog, a MessageBox, a popup menu, a window being dragged -- runs
/// inside one of that loop's `DispatchMessageW` calls until it closes. Until
/// then the core's mailbox is not drained, and **every agent's MCP call waits
/// for the person to answer the box**: measured on the test machine, a
/// `task_create` sat 30 s and timed out behind a delete confirmation.
///
/// A modal loop does dispatch a thread timer, so this is one. It ticks only
/// when the main loop has not gone round since the last look -- dispatched by
/// the main loop itself, it does nothing. `TICKS` is left alone, so the
/// watchdog's `PUMP BUSY` still reads a modal loop for what it is.
unsafe extern "system" fn modal_tick(_hwnd: HWND, _msg: u32, _id: usize, _time: u32) {
    static SEEN: AtomicU64 = AtomicU64::new(u64::MAX);
    static TICKING: AtomicBool = AtomicBool::new(false);
    let now = TICKS.load(Ordering::Relaxed);
    if SEEN.swap(now, Ordering::Relaxed) != now {
        // absence: means it was not reached -- the ticker had not started.
        if TICKING.swap(false, Ordering::Relaxed) {
            // process-wide: one core, one main loop
            plogf!("[loop] main loop going round again at tick {now}; the modal ticker stops");
        }
        return;
    }
    let app = APP.load(Ordering::Acquire);
    if app.is_null() {
        return;
    }
    // absence: means it was not reached -- no modal loop held the main loop
    // for a whole period, or the core was already in its tick further up.
    if tick_core(api(), app) && !TICKING.swap(true, Ordering::Relaxed) {
        // process-wide: one core, one main loop
        plogf!(
            "[loop] main loop held at tick {now} (a modal box, menu or drag); \
             the core is ticked every {MODAL_TICK_MS} ms until it comes back"
        );
    }
}

/// Whether to call ghostty_surface_draw from the window procedure.
/// Off by default: the renderer thread owns the WGL context, so a
/// main-thread draw has no context current. See dev-docs/windows/status.md.
static DRAW_ON_PAINT: AtomicU32 = AtomicU32::new(0);
/// How many key messages `ITfKeystrokeMgr` claimed before dispatch.
static TSF_ATE: AtomicU32 = AtomicU32::new(0);
/// Key messages that were sitting in the queue when the pump was asked.
///
/// **This counter is what makes "no swallows" a reading.** A probe that only
/// prints when something is wrong cannot tell "it did not happen" from "the
/// probe was not looking" -- which is exactly how a log with `TSF ate` zero
/// times came to be treated as evidence and was not.
static PUMP_KEYS_SEEN: AtomicU32 = AtomicU32::new(0);
/// …and how many of those the pump handed back to us.
static PUMP_KEYS_RETURNED: AtomicU32 = AtomicU32::new(0);
/// …and how many vanished: removed from the queue by the pump and never
/// returned. See `pump_probe` for why this path leaves no other trace.
static PUMP_SWALLOWED: AtomicU32 = AtomicU32::new(0);
/// The keyboard layout in force the last time a key message went past, so a
/// change can be logged at the moment it matters rather than polled.
static LAST_HKL: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
/// The bits of `WM_KEY*` lParam that name the key rather than describe the
/// moment: scan code (16-23) and the extended flag (24). Everything else --
/// repeat count, context code, and the previous/transition state bits that
/// broke two versions of the pump probe -- varies between two observations of
/// one message.
const KEY_IDENTITY_LPARAM: isize = 0x01FF_0000;

/// Key messages kept away from TSF because the core called them bindings.
static INTERCEPTED: AtomicU32 = AtomicU32::new(0);
/// Set while an intercepted key is being translated and dispatched, so the
/// few lines that trace that window can be printed without tracing every key.
static TRACING_INTERCEPT: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);
/// How many intercepted keys have been traced. Bounded: this is a question,
/// not a permanent feature.
static TRACED: AtomicU32 = AtomicU32::new(0);

/// Whether the current dispatch is one we are tracing (`keys.rs` asks).
pub fn tracing_intercept() -> bool {
    TRACING_INTERCEPT.load(std::sync::atomic::Ordering::Acquire)
}

/// One line of the interception trace.
///
/// # What this is measuring, and why guessing was not allowed
///
/// Intercepting a chord mid-composition ends the composition, and the
/// half-typed syllable reaches the terminal. The first explanation was that
/// the host's own focus move -- opening a tab, then `SetFocus` on the new
/// pane -- was what ended it, and a guard was put around that. **A real
/// machine refuted it by timestamp**: the composition ended **38ms after the
/// key was kept from TSF and 5ms before the tab existed**, so it was already
/// over before the focus moved at all.
///
/// **That is the same mistake twice in one evening**: finding something that
/// genuinely does end a composition, and stopping there, when an earlier
/// cause was sitting in front of it.
///
/// So this brackets the four steps between the two known timestamps.
/// Wherever `[ime] OnEndComposition` falls among these lines is the step that
/// ended it -- and the two candidates need opposite fixes:
///
///   * **inside `TranslateMessage`** -- TSF is reacting to a key it saw go
///     past the pump without being offered to it. Nothing we call; the guard
///     has to cover the whole window instead.
///   * **inside `DispatchMessageW`** -- something on our own dispatch path
///     does it, and that thing can be found and addressed directly.
pub fn trace_intercept(where_: &str) {
    if !tracing_intercept() {
        return;
    }
    // process-wide: a step in the message pump, which serves the thread
    plogf!("[key] trace {}", where_);
}

/// Whether the "pump returned a different key" diagnostic has been printed.
static MISMATCH_LOGGED: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// How many `[key] pump swallowed` lines to print before going quiet.
///
/// **Reaching it prints a line saying so.** A cap that saturates in silence
/// converts "the line is absent" from a reading into nothing at all, which is
/// the fault this whole probe exists to remove; the total is printed at exit
/// either way.
const SWALLOW_LOG_CAP: u32 = 40;

/// `composing`, if TSF is up and is not mid-borrow.
///
/// `None` means "could not ask", and is printed as such: the difference
/// between *not composing* and *unable to tell* is the whole reason this is
/// in the line at all.
fn composing_now() -> Option<bool> {
    IME.with(|c| {
        c.borrow()
            .as_ref()
            .and_then(|st| st.ime.try_borrow().ok().map(|i| i.composing))
    })
}

/// The input method's state for the window with the keyboard, as IMM sees
/// it: `composing` above is our own TSF document's, and a composition on a
/// window that document is not focused on -- the control room's panel had
/// one (group seq 243, 246) -- is in IMM and nowhere else. `imm=none` is
/// the window having no input context at all.
fn imm_state() -> String {
    use windows::Win32::UI::Input::Ime::{ImmGetCompositionStringW, ImmGetContext, ImmGetOpenStatus, ImmReleaseContext, GCS_COMPSTR};
    unsafe {
        let focus = windows::Win32::UI::Input::KeyboardAndMouse::GetFocus();
        if focus.0.is_null() {
            return "imm=n/a (no focus)".into();
        }
        let himc = ImmGetContext(focus);
        if himc.0.is_null() {
            return format!("imm=none (focus {:?})", focus.0);
        }
        let open = ImmGetOpenStatus(himc).as_bool();
        let bytes = ImmGetCompositionStringW(himc, GCS_COMPSTR, None, 0);
        let _ = ImmReleaseContext(focus, himc);
        format!("imm=open:{} comp:{} (focus {:?})", open, bytes.max(0) / 2, focus.0)
    }
}

/// Log the keyboard layout when it changes, at the moment a key goes past.
///
/// **Not a `WM_INPUTLANGCHANGE` handler**, deliberately: that message goes to
/// whichever window has focus, and the question here is "what layout was in
/// force for *this* key". Reading it beside the key ties the two together
/// without depending on which window a message happened to reach.
fn log_hkl_if_changed() {
    use windows::Win32::UI::Input::KeyboardAndMouse::GetKeyboardLayout;
    let hkl = unsafe { GetKeyboardLayout(0) }.0 as usize;
    if LAST_HKL.swap(hkl, Ordering::Relaxed) == hkl {
        return;
    }
    // process-wide: the layout belongs to the thread, not to any one window
    plogf!(
        "[key] keyboard layout now HKL=0x{:08x} (langid 0x{:04x})",
        hkl,
        (hkl & 0xFFFF) as u16
    );
}
/// How many times WM_PAINT actually made the *main thread* call
/// ghostty_surface_draw. Without this number, a clean-looking resize proves
/// nothing: it could just mean no paint was ever requested.
static PAINTS: AtomicU32 = AtomicU32::new(0);

thread_local! {
    /// The composition, and the store TSF talks to. Single-threaded on
    /// purpose: TSF is apartment-bound and every call here arrives on the
    /// message loop's thread.
    static IME: RefCell<Option<ImeState>> = const { RefCell::new(None) };
}

struct ImeState {
    /// The composition. Shared with the store, and reached from here only to
    /// retarget it at another tab's window.
    ime: Rc<RefCell<tsf::Ime>>,
    store: windows::core::ComObject<tsf::TextStore>,
    thread_mgr: windows::Win32::UI::TextServices::ITfThreadMgr,
    doc_mgr: windows::Win32::UI::TextServices::ITfDocumentMgr,
    _ctx: windows::Win32::UI::TextServices::ITfContext,
}

/// **The first frame**, read from an atomic rather than the state lock.
///
/// **`content_bounds` needs this and cannot take the lock**: it is called
/// from inside `layout`'s critical section, so a `state()` in there would
/// re-enter a non-re-entrant mutex -- on the anomaly path, which is to say
/// the path that only runs when something is already wrong. The lock scanner
/// caught it; the atomic is the same value without the hazard.
///
/// **It is the first frame, not "the" frame, and the difference is now real.**
/// One atomic held the answer to "which window?" for the whole process while
/// there was only ever one window to be the answer. There can be two now, and
/// this still names the first -- so every remaining reader of it is a place
/// that has not yet been asked which window it means. They are not silently
/// correct any more; they are silently *about window 1*. `winid::all()` is
/// the enumeration; `is_primary_frame` is the honest test for the two callers
/// that genuinely mean "the original one".
pub fn frame_hwnd_cached() -> HWND {
    HWND(HWND_G.load(Ordering::Acquire))
}

/// Is this the frame the process started with?
///
/// Used where a fact is genuinely singular no matter how many windows there
/// are -- the remembered window geometry is one rectangle in one file, so a
/// second window dragged across the screen must not overwrite where the first
/// one sits. **Asked explicitly rather than assumed**: before there was a
/// second window every `hwnd` in the frame's window procedure satisfied this
/// by accident, and code that relies on an accident reads exactly like code
/// that checked.
pub fn is_primary_frame(hwnd: HWND) -> bool {
    !hwnd.0.is_null() && hwnd.0 == HWND_G.load(Ordering::Acquire)
}

/// Make a top-level frame window, show it, and register it.
///
/// **One function, because the second window has to be made the same way as
/// the first.** This was thirty lines inside `main`, which is a fine place
/// for it right up until something else needs a window -- and then the
/// natural move is to write a second, shorter version of it somewhere else,
/// and the two drift. The parts that differ between the first frame and the
/// later ones are the parameter, not a second copy.
///
/// `primary` is what the first frame gets and no other: it publishes itself
/// into `HWND_G` and into `State.frame`, both of which are single-valued and
/// **both of which still assume one window**. A second frame deliberately
/// does not touch either -- overwriting them would not give window 2 a state
/// of its own, it would take window 1's away, and every reading would carry
/// on looking healthy while the strip, the layout and the session geometry
/// all quietly followed the newest window. Giving each window its own state
/// is B1-a; this function's job is to not prejudge it.
fn create_frame(hinst: HINSTANCE, primary: bool) -> Option<HWND> {
    create_frame_shown(hinst, primary, SW_SHOW)
}

/// `create_frame`, shown with `show` -- `SW_SHOWNOACTIVATE` for a window the
/// core opened behind (task 1823), which `SW_SHOW` would activate.
fn create_frame_shown(hinst: HINSTANCE, primary: bool, show: SHOW_WINDOW_CMD) -> Option<HWND> {
    let hwnd = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            w!("PolterHost"),
            w!("Polter"),
            // **WS_CLIPCHILDREN is load-bearing now.** The frame paints its
            // own content area (see strip::paint), and without this it would
            // paint straight over the panes -- children are only excluded
            // from a parent's drawing when the parent says so.
            WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            1000,
            700,
            None,
            None,
            Some(hinst),
            None,
        )
    };
    // **Reported, not `expect`ed.** `main` still treats a failed first frame
    // as fatal, but a `new_window` that cannot get a window must leave the
    // windows that exist alone -- panicking the process because the second
    // window failed is a worse outcome than the one being reported.
    let hwnd = match hwnd {
        Ok(h) => h,
        Err(e) => {
            // process-wide: there is no window for this line to be about --
            // the failure to make one is the whole of what it reports
            plogf!("[win] CreateWindowExW(frame) failed: {e:?}");
            return None;
        }
    };

    let dpi = unsafe { GetDpiForWindow(hwnd) } as f64;
    let scale = if dpi > 0.0 { dpi / 96.0 } else { 1.0 };
    if primary {
        HWND_G.store(hwnd.0 as *mut c_void, Ordering::Release);
    }
    // **Both registries, in one call, before anything can ask either of
    // them.** `winid::created` records the identity *and* the state -- see
    // its own documentation for why those two cannot be two statements here.
    //
    // It has to happen before `ShowWindow`, because showing a window
    // dispatches messages -- `WM_SIZE`, `WM_PAINT` -- and every one of those
    // handlers asks about the window's tabs. A frame that is visible before
    // it is tracked spends those messages being told it does not exist, and
    // the strip paints empty.
    //
    // Nothing between `CreateWindowExW` and this point can be counted as a
    // window by anybody, because nothing has asked yet.
    winid::created(hwnd);
    // **This window's own scale, measured from this window.** It used to be
    // one number for the process written only by the first frame, so a second
    // frame on a different display drew at the first one's DPI. Set after
    // `add_window`, because there is nothing to set it on before that.
    if let Some(mut w) = tabs::window(hwnd) {
        w.scale = scale;
    }

    shell::init_frame(hwnd);

    unsafe {
        let _ = ShowWindow(hwnd, show);
    }
    // **After `created`, so the tag in this line is one `winid` has already
    // paired with the handle.** Logged per window rather than process-wide
    // because dpi and scale are this window's, and the day the two frames sit
    // on displays of different DPI these two lines are the reading that says
    // so.
    wlogf!(hwnd, "[win] frame dpi={} scale={} primary={}", dpi, scale, primary);
    Some(hwnd)
}

/// A frame that is **not** the first one. See `create_frame`.
///
/// Exists so `tabs.rs` cannot pass `primary: true` by getting a boolean the
/// wrong way round -- there is exactly one caller entitled to that, it is in
/// this file, and a bare `bool` at a call site in another module is the kind
/// of argument that is read as "yes, make a frame" rather than "yes, and let
/// it claim to be the original".
pub fn create_frame_secondary(hinst: HINSTANCE) -> Option<HWND> {
    create_frame(hinst, false)
}

/// A secondary frame shown without being activated (task 1823): a page of
/// a project the core ordered opened, behind.
pub fn create_frame_secondary_behind(hinst: HINSTANCE) -> Option<HWND> {
    create_frame_shown(hinst, false, SW_SHOWNOACTIVATE)
}

pub fn api() -> &'static Api {
    unsafe { &*(API.load(Ordering::Acquire) as *const Api) }
}

/// The same, for callers that can run before the library is loaded.
///
/// **`api()` dereferences without checking**, which is correct for everything
/// that only runs once a surface exists and wrong for anything that might
/// not. `i18n::tr` is the first of the second kind: a string can be wanted by
/// a log line or a panic path, and a null dereference for the sake of a
/// translation is a poor trade.
/// The core's app handle, or null before start-up has made one.
///
/// **Guarded rather than unwrapped**, for the same reason `api_opt` is: a
/// menu cannot open this early, but a log line or a panic path can reach a
/// persona lookup before the app exists, and a null dereference for the sake
/// of an empty list would be a poor trade.
pub fn app_opt() -> ffi::App {
    APP.load(std::sync::atomic::Ordering::Acquire)
}

pub fn api_opt() -> Option<&'static Api> {
    let p = API.load(Ordering::Acquire) as *const Api;
    if p.is_null() {
        return None;
    }
    Some(unsafe { &*p })
}

/// Whether the main thread should draw in WM_PAINT (the `--polter-host-draw-on-paint`
/// experiment from M1; the renderer thread drives redraw otherwise).
pub fn draw_on_paint() -> bool {
    DRAW_ON_PAINT.load(Ordering::Relaxed) == 1
}

/// Count one main-thread paint and return the running total.
pub fn paint_tick() -> u32 {
    PAINTS.fetch_add(1, Ordering::Relaxed) + 1
}

/// Content scale **of the window the input method is composing in**.
///
/// `ghostty_surface_ime_point` answers in unscaled units; every pixel this
/// host hands to Windows is physical. Which window's scale that is matters
/// once the two can differ: a caret rectangle scaled by the other monitor's
/// DPI puts the candidate list next to the wrong glyph.
fn scale() -> f64 {
    let hwnd = IME.with(|c| {
        c.borrow()
            .as_ref()
            .and_then(|st| st.ime.try_borrow().ok().map(|i| i.hwnd))
    });
    // A pane window, so its frame is its parent.
    let frame = match hwnd {
        Some(h) if !h.0.is_null() => unsafe { GetParent(h) }.unwrap_or_default(),
        _ => HWND(std::ptr::null_mut()),
    };
    tabs::scale_of(frame)
}

// ------------------------------------------------- bridge used by tsf.rs
//
// tsf.rs deliberately knows nothing about libghostty. These functions are the
// entire surface between the composition and the terminal.

pub fn ime_log(msg: &str) {
    log_line(&format!("[ime] {msg}"));
}

/// Set while the host is rearranging its own windows.
///
/// **This exists because "the composition ended" and "the user finished a
/// word" are not the same event, and TSF reports only the first.**
///
/// `OnEndComposition` fires for both, with the same signature and with the
/// composed text still in the buffer either way. The handler used to commit
/// whatever it found there, on the stated assumption that a cancelled
/// composition arrives with an empty buffer. **That holds for a composition
/// the user abandoned and not for one the host interrupted**: the person
/// pressed `ctrl+shift+t`, got a new tab *and* the half-typed word `ni`.
///
/// # It used to be called `REFOCUSING`, and the name was itself a wrong answer
///
/// The first two explanations both blamed focus -- `SetFocus` on the new
/// pane, then focus generally -- and both were refuted by timestamps: the
/// composition ended before any focus moved. **The actual trigger is
/// `ShowWindow(SW_HIDE)` on the pane that is carrying the composition**, in
/// the layout pass that runs when panes are rearranged.
///
/// The name is now about what the host is doing rather than about which
/// mechanism was guessed to matter, **because two of those guesses have
/// already been wrong and the name outlived both.**
static HOST_SHUFFLING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Run `body` with [`HOST_SHUFFLING`] set, so a composition ended by the
/// window shuffling inside it is discarded rather than committed.
///
/// **A guard rather than a pair of calls**: `ShowWindow` (and `SetFocus`)
/// re-enter through TSF and can end the composition **synchronously**, so the
/// flag has to be up for the whole of the operation and down afterwards even
/// if something in between returns early.
pub fn with_host_shuffle<R>(body: impl FnOnce() -> R) -> R {
    use std::sync::atomic::Ordering;
    struct Guard;
    impl Drop for Guard {
        fn drop(&mut self) {
            HOST_SHUFFLING.store(false, Ordering::Release);
        }
    }
    HOST_SHUFFLING.store(true, Ordering::Release);
    let _g = Guard;
    body()
}

/// Whether a composition ending right now is one the host caused.
pub fn ending_because_of_host_shuffle() -> bool {
    HOST_SHUFFLING.load(std::sync::atomic::Ordering::Acquire)
}

/// The surface the input method is composing into.
///
/// **The window TSF is attached to, not "the active tab".** They were the
/// same answer while there was one window, and they are not now: the IME
/// document is retargeted at a particular pane by `ime_set_window`, so that
/// pane is what a composition belongs to. Asking for the active tab of the
/// first window instead would deliver a candidate the user picked in window 2
/// into window 1 -- and it would look entirely normal at the call site.
/// The pane a composition started in, for as long as it is in flight.
///
/// # Sending the right thing to the wrong pane
///
/// `ime_surface()` answers "the pane the input method is pointed at **now**".
/// That is the correct answer to a different question. When a composition is
/// interrupted by the host rearranging panes, the retarget has already
/// happened by the time the composition ends, so the preedit clear went to the
/// pane that had just been created:
///
/// ```text
/// set_preedit("ni") -> surface 0x…40f0     <- pane 1, where the typing was
/// [pane] 6 surface = 0x…7bc0               <- a new pane
/// set_preedit("ni") -> surface 0x…7bc0     <- pane 6
/// set_preedit("")   -> surface 0x…7bc0     <- pane 6
/// ```
///
/// Pane 1 never got the clear, so the underlined `ni` stayed on it: enter did
/// not run it and backspace did not delete it, because as far as the terminal
/// was concerned there was nothing there.
///
/// **The log had been telling the truth the whole time.** Every one of those
/// lines printed a real surface; nobody had asked *which* surface. **A line
/// that prints a correct value and a line that prints the correct object are
/// not the same line.**
///
/// So the pane is remembered when the composition starts and used until it
/// ends. **The hwnd is stored rather than the surface pointer**: a pane can be
/// destroyed mid-composition, and `surface_of` then answers null, where a
/// stale pointer would answer something that looks usable.
static COMPOSING_HWND: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());

/// Called from `tsf.rs` when a composition starts and ends.
pub fn ime_composition_owner(hwnd: Option<HWND>) {
    COMPOSING_HWND.store(
        hwnd.map(|h| h.0).unwrap_or(std::ptr::null_mut()),
        Ordering::Release,
    );
}

/// The surface a composition's text belongs to: the pane it started in while
/// one is in flight, otherwise whatever the IME is pointed at now.
fn composing_surface() -> ffi::Surface {
    let h = COMPOSING_HWND.load(Ordering::Acquire);
    if !h.is_null() {
        let s = tabs::surface_of(HWND(h));
        if !s.is_null() {
            return s;
        }
        // The pane went away mid-composition. Falling through is right: there
        // is nothing to draw on, and `ime_surface` will say so too.
    }
    ime_surface()
}

fn ime_surface() -> ffi::Surface {
    let hwnd = IME.with(|c| {
        c.borrow()
            .as_ref()
            .and_then(|st| st.ime.try_borrow().ok().map(|i| i.hwnd))
    });
    match hwnd {
        Some(h) if !h.0.is_null() => tabs::surface_of(h),
        _ => std::ptr::null_mut(),
    }
}

/// Hand the in-flight composition to the core so it draws it at the cursor.
///
/// # The empty string is the interesting call, and it used to fail in silence
///
/// Clearing the preedit is how the underlined text under the cursor goes
/// away. When a composition is discarded, that clear is the *only* thing that
/// removes it -- and if it does not happen, an unremovable `ni` sits on the
/// screen following the caret: enter does not run it, backspace does not
/// delete it, because as far as the terminal is concerned it is not there.
///
/// **The skip below was unreported**, and that made two very different faults
/// produce the same screen:
///
///   * the clear was never issued, because `ime_surface()` could not resolve
///     one (`try_borrow` losing to a TSF callback already inside the store,
///     or `ime.hwnd` pointing at a pane that has gone);
///   * the clear *was* issued and something afterwards drew the overlay again.
///
/// They need opposite fixes and they look identical from a chair, so the skip
/// now says so. **A silent early return is a fork in the diagnosis that leaves
/// no trace of which way it went.**
pub fn ime_set_preedit(text: &str) {
    let s = composing_surface();
    if s.is_null() {
        ime_log(&format!(
            "set_preedit({:?}) SKIPPED: no surface to send it to \
             (clearing an empty preedit is how the overlay is removed, so a skip \
             here leaves it on screen)",
            text
        ));
        return;
    }
    ime_log(&format!("set_preedit({:?}) -> surface {:?}", text, s));
    unsafe { (api().surface_preedit)(s, text.as_ptr() as *const _, text.len()) };
}

/// The user chose a candidate: feed it to the terminal as input.
pub fn ime_commit(text: &str) {
    let s = composing_surface();
    if s.is_null() {
        // Same reason as `ime_set_preedit`: a silent skip here means the
        // chosen text vanished, which reads as "the IME dropped my word".
        ime_log(&format!("commit({:?}) SKIPPED: no surface to send it to", text));
        return;
    }
    unsafe { (api().surface_text)(s, text.as_ptr() as *const _, text.len()) };
}

pub fn ime_cell_size() -> (i32, i32) {
    (
        CELL_W.load(Ordering::Acquire).max(1) as i32,
        CELL_H.load(Ordering::Acquire).max(1) as i32,
    )
}

/// Columns a UTF-16 run occupies, measured with the terminal's own table.
///
/// Three different counts live in this function and conflating any two is the
/// classic way to put a candidate window slightly off: `units` are what an ACP
/// indexes, `cps` are what the width table consumes, and the return value is
/// cells. A character outside the BMP is 2 units, 1 codepoint, and usually 2
/// cells -- all three differ, which is why none of them is used as a stand-in
/// for another.
pub fn ime_columns(units: &[u16]) -> i32 {
    if units.is_empty() {
        return 0;
    }
    let cps: Vec<u32> = char::decode_utf16(units.iter().copied())
        .map(|r| r.map(|c| c as u32).unwrap_or(0xFFFD))
        .collect();
    let f = api().grapheme_width;
    let mut total: i32 = 0;
    let mut i: usize = 0;
    while i < cps.len() {
        let mut w: u8 = 0;
        let used = unsafe { f(cps.as_ptr().add(i), cps.len() - i, &mut w) };
        if used == 0 {
            break; // documented: only when len == 0
        }
        total += w as i32;
        i += used;
    }
    total
}

/// The cursor cell as a client-area rectangle in physical pixels, in the
/// coordinates of the active tab's window.
///
/// `ghostty_surface_ime_point` gives a midpoint and a bottom edge in unscaled
/// units (see the note in ffi.rs); this turns that back into the cell.
pub fn ime_caret_cell() -> Option<RECT> {
    let s = ime_surface();
    if s.is_null() {
        return None;
    }
    let (cw, ch) = ime_cell_size();
    let (mut x, mut y, mut w, mut h) = (0f64, 0f64, 0f64, 0f64);
    unsafe { (api().surface_ime_point)(s, &mut x, &mut y, &mut w, &mut h) };
    // NOTE: `w` is ignored here on purpose. The core scales x/y/height by the
    // content scale but not width (Surface.zig says so, and says the reason is
    // unknown), so the four numbers are not in the same unit. Columns are
    // measured here instead, which needs no width from the core. At the test
    // machine's 96 dpi the discrepancy is invisible; on a scaled display it
    // would not be, so this is a real thing to re-check there.
    let _ = w;
    let sc = scale();
    let mid_x = x * sc;
    let bottom = y * sc;
    let cell_h = if h > 0.0 { (h * sc) as i32 } else { ch };
    let left = (mid_x as i32) - cw / 2;
    Some(RECT {
        left,
        top: bottom as i32 - cell_h,
        right: left + cw,
        bottom: bottom as i32,
    })
}

/// Tell TSF the composition moved without its text changing.
pub fn ime_layout_changed() {
    let store = IME.with(|c| c.borrow().as_ref().map(|st| st.store.clone()));
    if let Some(store) = store {
        store.notify_layout_change();
    }
}

pub fn ime_focus(on: bool) {
    let pair = IME.with(|c| {
        c.borrow()
            .as_ref()
            .map(|st| (st.thread_mgr.clone(), st.doc_mgr.clone()))
    });
    if let Some((tm, dm)) = pair {
        unsafe {
            let _ = if on { tm.SetFocus(&dm) } else { tm.SetFocus(None) };
        }
    }
}

/// Let TSF know a new tab's window exists, so focusing it finds a document.
pub fn ime_attach(hwnd: HWND) {
    let pair = IME.with(|c| {
        c.borrow()
            .as_ref()
            .map(|st| (st.thread_mgr.clone(), st.doc_mgr.clone()))
    });
    if let Some((tm, dm)) = pair {
        unsafe {
            let _ = tm.AssociateFocus(hwnd, &dm);
        }
    }
}

/// Point the composition at another tab's window.
///
/// `try_borrow_mut` rather than `borrow_mut`: TSF calls back into the store
/// from inside our own stack frames, and a panic here would be a crash in the
/// middle of somebody's typing. A miss means the caret rectangle is measured
/// against the previous window until the next focus change, which is visible
/// and recoverable.
pub fn ime_set_window(hwnd: HWND) {
    IME.with(|c| {
        if let Some(st) = c.borrow().as_ref() {
            match st.ime.try_borrow_mut() {
                Ok(mut ime) => ime.hwnd = hwnd,
                // **The frame, not the surface.** A pane is not a
                // registered window, so `wlogf!` would tag this line `w?` and
                // the line would say nothing about which terminal it is
                // reporting; `GA_ROOT` walks the child up to the frame it
                // lives in.
                //
                // It used to be worse than an unnameable line: `winid::of`
                // registered any handle it was handed, so a pane here minted
                // a "window" that is not one and `count()` -- the number the
                // shutdown rule reads -- carried it forever. `of` only looks
                // now, which is why the cost of getting this wrong is a
                // missing name rather than a process that will not exit.
                Err(_) => wlogf!(
                    unsafe { GetAncestor(hwnd, GA_ROOT) },
                    "[ime] set_window skipped: composition in flight"
                ),
            }
        }
    });
}

/// Stand up TSF for this thread and point it at the terminal window.
///
/// Order matters: the document manager has to exist and be associated with the
/// HWND before the window can take focus, or the first composition goes
/// nowhere. Called after the first surface exists so `ime_caret_cell` has
/// something to answer with.
fn ime_init(hwnd: HWND) -> bool {
    use windows::core::ComObject;
    use windows::Win32::System::Com::*;
    use windows::Win32::UI::TextServices::*;
    unsafe {
        if let Err(e) = CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok() {
            // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
            plogf!("[ime] CoInitializeEx failed: {e:?}");
            return false;
        }
        let thread_mgr: ITfThreadMgr =
            match CoCreateInstance(&CLSID_TF_ThreadMgr, None, CLSCTX_INPROC_SERVER) {
                Ok(t) => t,
                Err(e) => {
                    // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
                    plogf!("[ime] CoCreateInstance(TF_ThreadMgr) failed: {e:?}");
                    return false;
                }
            };
        let ex: ITfThreadMgrEx = match thread_mgr.cast() {
            Ok(x) => x,
            Err(e) => {
                // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
                plogf!("[ime] ITfThreadMgrEx cast failed: {e:?}");
                return false;
            }
        };
        let mut client_id = 0u32;
        if let Err(e) = ex.ActivateEx(&mut client_id, 0) {
            // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
            plogf!("[ime] ActivateEx failed: {e:?}");
            return false;
        }
        // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
        plogf!("[ime] ActivateEx ok, clientId={client_id}");

        let doc_mgr = match thread_mgr.CreateDocumentMgr() {
            Ok(d) => d,
            Err(e) => {
                // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
                plogf!("[ime] CreateDocumentMgr failed: {e:?}");
                return false;
            }
        };

        let ime = Rc::new(RefCell::new(tsf::Ime::new(hwnd)));
        let store: ComObject<tsf::TextStore> = tsf::TextStore::new(ime.clone()).into();
        let punk: windows::core::IUnknown = store.to_interface();

        let mut ctx: Option<ITfContext> = None;
        let mut edit_cookie = 0u32;
        if let Err(e) = doc_mgr.CreateContext(client_id, 0, &punk, &mut ctx, &mut edit_cookie) {
            // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
            plogf!("[ime] CreateContext failed: {e:?}");
            return false;
        }
        let ctx = match ctx {
            Some(c) => c,
            None => {
                // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
                plogf!("[ime] CreateContext gave no context");
                return false;
            }
        };
        if let Err(e) = doc_mgr.Push(&ctx) {
            // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
            plogf!("[ime] Push failed: {e:?}");
            return false;
        }
        let _ = thread_mgr.AssociateFocus(hwnd, &doc_mgr);
        let _ = thread_mgr.SetFocus(&doc_mgr);
        // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
        plogf!("[ime] context pushed, editCookie={edit_cookie}  <<< TSF READY");

        IME.with(|c| {
            *c.borrow_mut() = Some(ImeState {
                ime,
                store,
                thread_mgr,
                doc_mgr,
                _ctx: ctx,
            });
        });
        true
    }
}

// -------------------------------------------------------------- callbacks

// unused-arg: `_ud` is this host's own pointer coming back, and there is
// nothing to wake -- the window thread's own message loop is the wakeup. The
// core's answer is not being discarded here; there is no answer in it.
extern "C" fn cb_wakeup(_ud: *mut c_void) {}

// ------------------------------------------------------------- clipboard
//
// **Both of these were stubs, and the copy path reported success while doing
// nothing** -- the one shape of defect that no amount of checking the logs
// would have caught, because its log was green. What was missing was not the
// knowledge of how to write a clipboard (`tabs::copy_to_clipboard` has been
// complete since the tab titles needed it) but the wiring.
//
// **The read side answers with `ghostty_clipboard_read_result_e`, and its
// `STARTED` is 0.** It was a `bool` until the 0.8 upstream merge; see
// `ffi::CLIPBOARD_READ_STARTED` for what keeping the `bool` would have done.

/// Something wants the clipboard read: a paste, an OSC 52 or Kitty read, or a
/// mode 5522 paste event that only wants the list of types.
///
/// **The answer is a fact about the clipboard, and the core decides what to
/// do with it** -- `embedded.zig` is deliberately not second-guessing it:
///
///  * `STARTED` -- we completed the request (synchronously, below, which is
///    what macOS does too). A paste keybind treats the key as consumed.
///  * `UNAVAILABLE` -- the clipboard is there but has nothing we can serve
///    for what was asked: no text on it, or it could not be opened right now
///    (another process holds it). A paste keybind is then *not* performed,
///    so ctrl+v falls through to the shell as 0x16 -- the behaviour
///    `Config.zig` promises for an empty clipboard.
///  * `UNSUPPORTED` -- that clipboard cannot be read at all: the selection
///    clipboard, which Windows does not have, or a pane with no surface.
///
/// **Every path that does not call `complete_clipboard_request` returns
/// something other than `STARTED`.** See `ffi::ReadClipboardCb` for why.
extern "C" fn cb_read_clipboard(
    ud: *mut c_void,
    kind: u32,
    state: *mut c_void,
    mimes: *const *const std::os::raw::c_char,
    n_mimes: usize,
    list: bool,
) -> u32 {
    let pane = ud as u64;
    if kind != ffi::CLIPBOARD_STANDARD {
        // See `cb_write_clipboard` for why this is refused rather than mapped.
        logf!("[clip] read kind={} pane={} -> unsupported: no selection clipboard on Windows", kind, pane);
        return ffi::CLIPBOARD_READ_UNSUPPORTED;
    }
    let surface = tabs::surface_of_pane(pane);
    if surface.is_null() {
        logf!("[clip] read kind={} pane={} -> unsupported: no surface for that pane", kind, pane);
        return ffi::CLIPBOARD_READ_UNSUPPORTED;
    }
    // The only representation this host can serve is text. The core spells
    // every text-like type `text/plain` before it gets here. (An image or a
    // file list is served as text too -- as a path. See below.)
    let wanted: Vec<String> = if mimes.is_null() {
        Vec::new()
    } else {
        unsafe { std::slice::from_raw_parts(mimes, n_mimes) }
            .iter()
            .filter(|p| !p.is_null())
            .map(|&p| unsafe { std::ffi::CStr::from_ptr(p) }.to_string_lossy().to_string())
            .collect()
    };
    let wants_text = wanted.iter().any(|m| m == "text/plain");
    // The text is read when it is wanted *or* when a listing is asked for,
    // because "is there text on it" is the whole of what the listing can say.
    let text = if wants_text || list {
        match tabs::read_clipboard_text() {
            Ok(t) if !t.is_empty() => Some(t),
            Ok(_) => None,
            Err(why) => {
                logf!("[clip] read pane={}: {}", pane, why);
                None
            }
        }
    } else {
        None
    };
    // No text, and text is what was asked for: copied files paste as their
    // paths and a bitmap as the path of a PNG saved from it (`shots.rs`).
    // `choose` is the whole rule -- text first, then files, then an image, and
    // with `clipboard-paste-image` off nothing but text, which leaves `text`
    // as it was read above and this function as it was before any of this.
    let text = if wants_text {
        use polter_shots::paste::{choose, Available, Source};
        // An image is turned into a file only for the person pasting. A
        // program reading the clipboard (OSC 52) arrives here with the same
        // `text/plain` request and must get what is there, not a path to a
        // file it never asked to have written.
        let pasting = unsafe { (api().clipboard_request_is_paste)(state) };
        let on = Available {
            text: text.is_some(),
            files: shots::has_files(),
            image: pasting && shots::has_image(),
        };
        match choose(on, shots::enabled()) {
            Source::Text | Source::Nothing => text,
            Source::Files => shots::files_text(pane),
            Source::Image => shots::image_text(pane),
        }
    } else {
        text
    };
    // Nothing to serve and no listing asked for: there is nothing to complete
    // the request with, so it is not started. **This is the ctrl+v-on-an-
    // empty-clipboard path**, and it must not answer `STARTED`.
    if text.is_none() && !list {
        logf!(
            "[clip] read kind={} pane={} mimes={:?} -> unavailable: nothing to serve",
            kind, pane, wanted
        );
        return ffi::CLIPBOARD_READ_UNAVAILABLE;
    }

    let mime = c"text/plain";
    let contents: Vec<ffi::ClipboardContent> = match (&text, wants_text) {
        (Some(t), true) => vec![ffi::ClipboardContent {
            mime: mime.as_ptr(),
            data: t.as_ptr() as *const std::os::raw::c_char,
            len: t.len(),
        }],
        _ => Vec::new(),
    };
    let available: Vec<*const std::os::raw::c_char> = match (&text, list) {
        (Some(_), true) => vec![mime.as_ptr()],
        _ => Vec::new(),
    };
    logf!(
        "[clip] read kind={} pane={} mimes={:?} list={} -> started: {} chars, {} listed",
        kind,
        pane,
        wanted,
        list,
        if contents.is_empty() { 0 } else { text.as_deref().map_or(0, |t| t.chars().count()) },
        available.len()
    );
    // **`confirmed: false`.** `clipboard-paste-protection` defaults to true,
    // and this is what keeps it working: the core gets to look at the text
    // and ask before pasting something that could run on arrival. Passing
    // `true` here would answer that question on the user's behalf, always.
    let complete = ffi::ClipboardComplete {
        contents: contents.as_ptr(),
        contents_len: contents.len(),
        available: available.as_ptr(),
        available_len: available.len(),
        confirmed: false,
        remember: false,
    };
    // Everything `complete` points at lives until the end of this function,
    // and the core only borrows it for the call.
    unsafe {
        (api().surface_complete_clipboard_request)(surface, &complete, state);
    }
    ffi::CLIPBOARD_READ_STARTED
}

/// The first text-like representation in a borrowed content array, the same
/// rule the core uses (`terminal.clipboard.isTextMime`).
///
/// **Reads `len` bytes, never up to a NUL**: `data` is binary-safe and is not
/// terminated.
fn clip_text_of(contents: *const ffi::ClipboardContent, n: usize) -> Option<(String, String)> {
    if contents.is_null() || n == 0 {
        return None;
    }
    let items = unsafe { std::slice::from_raw_parts(contents, n) };
    items.iter().find_map(|c| {
        if c.mime.is_null() {
            return None;
        }
        let mime = unsafe { std::ffi::CStr::from_ptr(c.mime) }.to_string_lossy().to_string();
        let text_like = matches!(
            mime.as_str(),
            "text/plain" | "text/plain;charset=utf-8" | "UTF8_STRING" | "TEXT" | "STRING"
        );
        if !text_like {
            return None;
        }
        let data = if c.data.is_null() || c.len == 0 {
            String::new()
        } else {
            let bytes = unsafe { std::slice::from_raw_parts(c.data as *const u8, c.len) };
            String::from_utf8_lossy(bytes).to_string()
        };
        Some((mime, data))
    })
}

/// The core looked at the request and wants the user to agree first.
///
/// **This fires on any ordinary multi-line paste** (unbracketed text that is
/// not `input.paste.isSafe`), so it is not an exotic path -- leaving it empty,
/// as it once was, means pasting a two-line command silently does nothing. It
/// also fires for OSC 52 and Kitty reads under `clipboard-read = ask`, and for
/// Kitty writes under `clipboard-write = ask`.
///
/// So it asks. A `MessageBox` is not the dialog `s4.md` §J wants (macOS has
/// 195 lines of `ClipboardConfirmation` with the text shown in full), and it
/// is recorded as that block still being unwritten.
///
/// **Yes completes with exactly what was shown, `confirmed: true`.** The
/// confirmation's contents are borrowed for this callback, and the
/// `MessageBox` runs inside it, so they are still valid when we complete.
/// `confirmed: true` is what stops the core asking again -- with `false`, an
/// OSC 52 read under `clipboard-read = ask` would call straight back in here.
///
/// **No is `deny_clipboard_request`.** The core answers the protocol (an
/// empty OSC 52 reply, a Kitty `EPERM`, nothing at all for a paste or a
/// write) and frees the state.
extern "C" fn cb_confirm_read_clipboard(
    ud: *mut c_void,
    confirm: *const ffi::ClipboardConfirm,
    state: *mut c_void,
    req: u32,
) {
    let pane = ud as u64;
    let surface = tabs::surface_of_pane(pane);
    if surface.is_null() {
        // Nothing to answer against: the surface that owns `state` is gone.
        logf!("[clip] confirmation requested: pane={} req={} has no surface; dropped", pane, req);
        return;
    }
    if confirm.is_null() {
        logf!("[clip] confirmation requested: pane={} req={} with no payload; denied", pane, req);
        unsafe { (api().surface_deny_clipboard_request)(surface, state) };
        return;
    }
    let c = unsafe { &*confirm };
    let text = clip_text_of(c.contents, c.contents_len).map(|(_, d)| d).unwrap_or_default();
    let name = if c.name.is_null() {
        None
    } else {
        Some(unsafe { std::ffi::CStr::from_ptr(c.name) }.to_string_lossy().to_string())
    };
    logf!(
        "[clip] confirmation requested: pane={} req={} name={:?} {} contents, {} chars of text, {} lines",
        pane,
        req,
        name,
        c.contents_len,
        text.chars().count(),
        text.lines().count()
    );

    // Enough of it to judge by, and not so much that the box does not fit.
    let mut preview: String = text.chars().take(400).collect();
    if text.chars().count() > 400 {
        preview.push_str("\n…");
    }
    // **Every sentence is the core's own, word for word**
    // (`clipboard_confirmation_dialog.zig`), and all of them are in `po/`
    // with translations -- so this box asks in the same words as the GTK one
    // instead of putting a second wording of one warning into every
    // catalogue.
    //
    // The line count is the one thing those sentences do not carry, and it is
    // worth keeping: "may contain commands" reads very differently for two
    // lines and for two hundred. It is a separate msgid so the number can
    // move within its own sentence.
    let (title, warning) = match req {
        ffi::CLIPBOARD_REQUEST_OSC_52_READ | ffi::CLIPBOARD_REQUEST_KITTY_READ => (
            i18n::tr("Authorize Clipboard Access"),
            i18n::tr(
                "An application is attempting to read from the clipboard. The current clipboard contents are shown below."
            ),
        ),
        ffi::CLIPBOARD_REQUEST_OSC_52_WRITE | ffi::CLIPBOARD_REQUEST_KITTY_WRITE => (
            i18n::tr("Authorize Clipboard Access"),
            i18n::tr(
                "An application is attempting to write to the clipboard. The current clipboard contents are shown below."
            ),
        ),
        _ => (
            i18n::tr("Warning: Potentially Unsafe Paste"),
            i18n::tr(
                "Pasting this text into the terminal may be dangerous as it looks like some commands may be executed."
            ),
        ),
    };
    // The program's own name, when the protocol carries one, is the first
    // thing worth knowing about who is asking. Not translated: it is a name.
    let warning = match &name {
        Some(n) => format!("{}\n\n{}", n, warning),
        None => warning,
    };
    let body = format!(
        "{}\n\n{}\n\n{}",
        warning,
        preview,
        i18n::tr("{} lines in all.").replace("{}", &text.lines().count().to_string())
    );
    let yes = unsafe {
        let b: Vec<u16> = body.encode_utf16().chain(Some(0)).collect();
        let t: Vec<u16> = title.encode_utf16().chain(Some(0)).collect();
        MessageBoxW(
            // The confirmation is modal over a window; which one is the
            // same gap every panel has. See `tabs::overlay_frame`.
            Some(tabs::overlay_frame()),
            windows::core::PCWSTR(b.as_ptr()),
            windows::core::PCWSTR(t.as_ptr()),
            MB_YESNO | MB_ICONWARNING,
        ) == IDYES
    };
    logf!("[clip] confirmation: pane={} req={} answered {}", pane, req, if yes { "yes" } else { "no" });
    if !yes {
        unsafe { (api().surface_deny_clipboard_request)(surface, state) };
        return;
    }
    // We have no "remember this" UI, so `can_remember` is never offered and
    // `remember` is always false: a session grant the user did not see
    // offered is not one they gave.
    let complete = ffi::ClipboardComplete {
        contents: c.contents,
        contents_len: c.contents_len,
        available: c.available,
        available_len: c.available_len,
        confirmed: true,
        remember: false,
    };
    unsafe {
        (api().surface_complete_clipboard_request)(surface, &complete, state);
    }
}

/// Something asked for data to be put on the clipboard.
///
/// **The payload is an array of `{mime, data, len}`, not a string.** Read as
/// one C string it yields the mime type, so a copy would put `text/plain` on
/// the clipboard and report success -- which is this defect exactly, with a
/// different cause. And `data` is not NUL-terminated: it is read by `len`.
extern "C" fn cb_write_clipboard(
    ud: *mut c_void,
    kind: u32,
    content: *const ffi::ClipboardContent,
    n: usize,
    confirm: bool,
) {
    let pane = ud as u64;
    if kind != ffi::CLIPBOARD_STANDARD {
        // **Refused rather than mapped onto the one clipboard Windows has.**
        // `supports_selection_clipboard` is false and the core gates on it,
        // so this should not arrive from a normal path -- but OSC 52 can ask
        // directly, and honouring it would let a remote program overwrite the
        // clipboard the user is actually holding, through an action the user
        // never took.
        logf!("[clip] write kind={} pane={} -> refused: Windows has one clipboard and we declare no selection support", kind, pane);
        return;
    }
    if confirm {
        // `clipboard-write` defaults to `allow`, so reaching here means the
        // user set it to `ask`. We cannot ask, so we must not answer.
        logf!("[clip] write kind={} pane={} -> refused: clipboard-write=ask and this host has no confirmation UI", kind, pane);
        return;
    }
    if content.is_null() || n == 0 {
        logf!("[clip] write kind={} pane={} -> nothing to write (count={})", kind, pane, n);
        return;
    }
    // **Only a text-like entry is written.** A Kitty write can carry an image
    // or any other type, and this host only knows how to hold text; putting
    // PNG bytes on the clipboard as text would be a copy that reports success
    // and delivers garbage. An empty text entry is a real request -- Kitty
    // uses it to clear the clipboard -- and is written as such.
    let Some((mime, data)) = clip_text_of(content, n) else {
        logf!("[clip] write kind={} pane={} count={} -> refused: no text-like entry; this host only holds text", kind, pane, n);
        return;
    };
    match tabs::copy_to_clipboard(&data) {
        Ok(()) => logf!(
            "[clip] write kind={} pane={} count={} mime={:?} len={} -> ok",
            kind, pane, n, mime, data.chars().count()
        ),
        // **"Wrote" and "wrote successfully" are two lines on purpose.** The
        // defect being fixed here was the gap between them.
        Err(why) => logf!(
            "[clip] write kind={} pane={} count={} mime={:?} len={} -> FAILED: {}",
            kind, pane, n, mime, data.chars().count(), why
        ),
    }
}
/// A surface asked to be closed -- its shell exited, or something asked for
/// it to go. `userdata` is the pane id we put in `ghostty_surface_config_s`,
/// which is the only thing that says *which* pane this is: with splits,
/// quitting the whole process here would close three panes because one shell
/// exited.
extern "C" fn cb_close_surface(ud: *mut c_void, confirm: bool) {
    let id = ud as u64;
    logf!("[action] close_surface pane={}", id);
    if id == 0 {
        // No pane id means we cannot tell which one; closing nothing is safer
        // than closing the wrong one.
        // process-wide: with no pane id there is no window to name -- that is
        // exactly what this line reports
        plogf!("[action] close_surface with no pane id -- ignored");
        return;
    }
    // **The window comes from the pane, not from the target.** This callback
    // is handed a pane id and nothing else -- there is no `Target` here -- and
    // the pane is in exactly one window. Asking `frame_hwnd()` instead would
    // send a shell that exited in window 2 to close a pane in window 1, which
    // has one: it would close *some other pane*, because pane ids are unique
    // and the lookup would simply find nothing to remove.
    //
    match tabs::frame_of_pane(id) {
        // ⚠️ **The second argument is the core's answer, and it used to be
        // thrown away** (it was spelled `_confirm`). `Surface.close` computes
        // `needsConfirmQuit` -- the configuration, whether the child has
        // exited, whether the cursor is at a prompt -- and hands the result
        // here. Ignoring it is how a keybinding could close a tab with a build
        // running in it and say nothing. Task 422.
        Some(frame) if confirm => {
            logf!("[close] pane={} the core wants this confirmed", id);
            // Not `close_pane_asking` directly: this callback is on whatever
            // thread the core used, and the box belongs to the window's.
            let _ = unsafe {
                windows::Win32::UI::WindowsAndMessaging::PostMessageW(
                    Some(frame),
                    WM_ASK_CLOSE_PANE,
                    WPARAM(id as usize),
                    LPARAM(0),
                )
            };
        }
        Some(frame) => tabs::post_op(frame, tabs::Op::ClosePane(id), "close_surface callback"),
        // process-wide: the pane is in no window this host is tracking, which
        // is the fact being reported
        None => plogf!("[ops] ClosePane pane={} is in no live window; not queued", id),
    }
}

/// The surface an action was aimed at, or `None`.
///
/// **`ghostty_target_u` is a union whose only member is a surface**, so when
/// the tag says `APP` that field is not a surface -- it is whatever happened
/// to be in those eight bytes. Reading it unconditionally is how a per-surface
/// fact gets filed against a pointer that names nothing, and the result looks
/// exactly like a correct program until two surfaces disagree.
///
/// One function so that every arm that needs a target asks the same question;
/// three arms doing it inline is three chances for the fourth to forget.
fn target_surface(target: &Target) -> Option<Surface> {
    if target.tag != ffi::TARGET_SURFACE || target.surface.is_null() {
        return None;
    }
    Some(target.surface)
}

/// The window an action came from: the one owning the surface it was aimed at.
///
/// **This is the answer `post_op` needs, and the reason it is a lookup rather
/// than a default.** Every queued action used to run on the first window,
/// because the queue woke the first window and nothing carried an address.
/// The address was available the whole time -- the core says which surface it
/// is acting on, and a surface is in exactly one window.
///
/// `None` is a real answer, not a gap to be papered over: an app-targeted
/// action names no surface and therefore no window. Its callers refuse rather
/// than pick one.
fn origin_window(target: &Target) -> Option<HWND> {
    tabs::frame_of_surface(target_surface(target)?)
}

/// Queue an op against the window an action came from.
///
/// **The refusal is here, once, rather than at nineteen call sites.** The
/// thing this must never do is fall back to a window -- an action with no
/// window that runs on "the current one" is a tab appearing in a window
/// nobody asked, with a log that reads entirely normal.
/// One `[action]` line, from the window the action came from.
///
/// **Every arm of `cb_action` is about one window** -- the core performed
/// something for a surface, and `origin` is the frame that surface lives in.
/// With two windows open, `[action] new_tab` says nothing a reader can use;
/// with the origin in front of it, it says which window just grew a tab.
///
/// The `None` arm is not a fallback: an action that names no surface is a
/// fact about the process, and it says so rather than picking a window. Both
/// halves go through `wlogf!`/`plogf!`, so the log checker still sees a
/// classified site here -- and `alogf!` itself is spelled out in that
/// checker, because a macro it does not know about is a site it cannot see.
macro_rules! alogf {
    ($origin:expr, $($a:tt)*) => {{
        match $origin {
            Some(__f) => $crate::wlogf!(__f, $($a)*),
            // process-wide: the action named no surface, so there is no window
            // this line could belong to
            None => $crate::plogf!($($a)*),
        }
    }};
}

/// Open the config file with the OS, the way `open_config` always did here.
/// The core decides *where* the config is; only the opening is ours.
///
/// **Called directly** by the `new_window` mode of `open_config` and by the
/// settings window's "Open config file…" (settings.md §3.2, §7) -- not by
/// performing `open_config`, whose `os_open` mode now opens the settings
/// window, which would be that button opening its own window.
pub fn open_config_file(origin: Option<HWND>) -> bool {
    let s = unsafe { (api().config_open_path)() };
    if s.ptr.is_null() || s.len == 0 {
        alogf!(origin, "[action] open_config: the core reported no path");
        return false;
    }
    let bytes = unsafe { std::slice::from_raw_parts(s.ptr as *const u8, s.len) };
    let path = String::from_utf8_lossy(bytes).into_owned();
    unsafe { (api().string_free)(s) };
    // **Off the window thread, through the one place that does it.**
    // Task 292's cause is two adjacent shell opens where the first is
    // cold; this is one of the three sites that could supply either half.
    // See `shellopen::detached` for why waiting here is the part that was
    // wrong.
    //
    // **The answer changes meaning with the thread.** `true` now says
    // this host took the request on, not that the shell accepted it --
    // which is the same trade `poltergeist_close` makes, and it is
    // honest for the same reason: the outcome is logged, not dropped.
    // **Notepad when nothing claims `.polter`** (task 999). Handed to the
    // shell, an unclaimed file only puts up "How do you want to open this
    // file?" and reports success; the macOS side opens the default text
    // editor, and on Windows that is Notepad.
    let assoc = shellopen::association(".polter");
    let opener = polter_settings_shell::general::config_opener(assoc.as_deref());
    let took = match opener {
        polter_settings_shell::general::Opener::Associated => shellopen::detached(origin, "[action] open_config", path.clone()),
        polter_settings_shell::general::Opener::Notepad => shellopen::detached_program(
            origin,
            "[action] open_config",
            "notepad.exe".to_string(),
            polter_settings_shell::general::notepad_args(&path),
        ),
    };
    alogf!(origin, "[action] open_config {:?} -> {:?} (.polter is claimed by {:?}); handed off: {}", path, opener, assoc, took);
    took
}

fn queue_from(origin: Option<HWND>, op: tabs::Op, from: &'static str) -> bool {
    match origin {
        Some(frame) => {
            tabs::post_op(frame, op, from);
            true
        }
        None => {
            // process-wide: the action named no surface, so there is no window
            // for this line to belong to -- which is the fact being reported
            plogf!("[ops] {} from {}: the action names no window; not queued", op.name(), from);
            false
        }
    }
}

/// What the core is handed as the action callback: `cb_action`, and then
/// the answer passed on to a key that is waiting for it.
///
/// A key the control room handed to the core wants to know what became of
/// it (`control_room_keys::asking`, task 1439): the core's "taken" is not
/// "done", and the only place that knows whether the host did the thing is
/// here. At any other time, and on any other thread, `answered` tells
/// nobody. **`cb_action` itself is unchanged and is still the one place
/// that answers an action** -- the gates and the core's tests read it by
/// that name.
extern "C" fn action_cb_told(app: App, target: Target, action: Action) -> bool {
    let carried_out = cb_action(app, target, action);
    control_room_keys::answered(carried_out);
    carried_out
}

/// The last answer given to `poltergeist_grouping` for each surface, so
/// that only a changed one is logged (`polter_hostlog::Changes`).
fn grouping_answers() -> &'static std::sync::Mutex<polter_hostlog::Changes<usize, Option<(u64, u64)>>> {
    static ANSWERS: std::sync::OnceLock<std::sync::Mutex<polter_hostlog::Changes<usize, Option<(u64, u64)>>>> =
        std::sync::OnceLock::new();
    ANSWERS.get_or_init(|| std::sync::Mutex::new(polter_hostlog::Changes::new(4096)))
}

// unused-arg: `_app` is the app handle this host already holds; the target
// and the action carry everything an arm needs. Nothing the core computed is
// being thrown away with it.
extern "C" fn cb_action(_app: App, target: Target, action: Action) -> bool {
    use tabs::Op;
    // Resolved once, at the top, so every arm below answers "which window"
    // the same way and a new arm cannot answer it differently by accident.
    let origin = origin_window(&target);
    match action.tag {
        // The core owns the command list and the actions; the host only
        // renders and dispatches. Queued rather than done inline: `cb_action`
        // can arrive on the core's thread, and showing a window off the
        // owning thread is undefined.
        ffi::ACTION_TOGGLE_COMMAND_PALETTE => {
            // **Over the window that asked.** It used to open over window 1
            // wherever it was invoked, which with two windows is the one that
            // did not ask -- and it looks exactly like the feature working.
            palette::request_toggle(origin);
            true
        }

        // Search: the core owns the search, the host owns a text box and a
        // counter. All four only copy and post -- `cb_action` can be on the
        // core's thread, and the `start_search` needle is only valid for the
        // duration of this call.
        ffi::ACTION_START_SEARCH => {
            // **The target travels with the needle.** The core says which
            // surface it started searching; without passing it on, the host
            // knows a search is open and not whose, and everything it sends
            // back goes to whichever surface happens to be focused. See
            // `search::Model::surface`.
            search::on_start(
                action.as_cstr().and_then(|c| c.to_str().ok()),
                target_surface(&target),
            );
            true
        }
        // **All three carry the surface, the same way `start_search` above
        // does.** They did not, and the asymmetry was the whole finding: the
        // arm that opens the bar was written with a comment explaining that
        // without the surface "the host knows a search is open and not
        // whose", and the three arms that end it and count it then went and
        // did exactly that. With two surfaces searching, a count could land
        // under the other one's bar and nothing downstream could tell -- by
        // then they are integers.
        ffi::ACTION_END_SEARCH => search::on_end(target_surface(&target)),
        ffi::ACTION_SEARCH_TOTAL => {
            search::on_count(target_surface(&target), Some(action.as_isize()), None)
        }
        ffi::ACTION_SEARCH_SELECTED => {
            search::on_count(target_surface(&target), None, Some(action.as_isize()))
        }

        // The pending-key indicator.
        // **Both carry the window now.** A pending-key sign in window 1's
        // corner while the chord is being typed in window 2 is worse than no
        // sign: it says a key is pending in a window where none is.
        ffi::ACTION_KEY_SEQUENCE => {
            let (active, tag, key, mods) = action.as_key_sequence();
            keyseq::on_key_sequence(origin, active, tag, key, mods);
            true
        }
        ffi::ACTION_KEY_TABLE => {
            let (tag, name) = action.as_key_table();
            keyseq::on_key_table(origin, tag, name.as_deref());
            true
        }

        // The read-only badge. The core owns the state; the host paints the
        // last thing it said.
        // Mode 1 wants the file in an editor in a new terminal window, which
        // needs a surface with a command -- logged rather than silently
        // treated as mode 0, because "it opened the wrong way" is a bug report
        // and "nothing happened" is not.
        //
        // `os_open` -- which the core's `default` is an alias of, so Ctrl+,
        // arrives as this -- opens the settings window; `new_window` still
        // opens the file (settings.md §3.2). The settings window's own
        // "Open config file…" calls `open_config_file` directly, never this
        // action, or it would open itself.
        ffi::ACTION_OPEN_CONFIG => {
            let mode = action.as_i32();
            if mode == 0 {
                // absence: means it was not reached -- every `os_open` says
                // this, so a Ctrl+, with no such line never got to the host
                alogf!(origin, "[action] open_config os_open -> the settings window");
                settings_win::request(polter_settings_shell::Route::none(), origin.unwrap_or_default());
                return true;
            }
            alogf!(origin, "[action] open_config mode {} not supported; opening with the OS", mode);
            open_config_file(origin)
        }

        // **Read-only is per surface, and this arm used to drop `target`.**
        // One `AtomicBool` for the whole process is why a split showed the
        // right-hand pane's menu with the left-hand pane's tick: both panes
        // were reading one flag that whichever surface spoke last had set.
        // Float the window. The mode is `ghostty_action_float_window_e`
        // (on / off / toggle), and it is a *window* property, so the target
        // does not have to be a surface.
        // **Floating is a property of a window, and the arm has one.** It
        // used to pin window 1 wherever the toggle was used, which with two
        // windows open is the wrong window and looks like the feature working.
        ffi::ACTION_FLOAT_WINDOW => {
            prompt::request_float(origin, action.as_i32());
            true
        }

        // The title box. **The payload is the whole point**: one tag carries
        // three different requests (surface / tab / window), and an arm that
        // ignored it would rename the wrong thing while looking correct.
        ffi::ACTION_PROMPT_TITLE => {
            // **The target rides along.** The typed name is sent back through
            // a binding, and a binding with no surface goes to whichever one
            // has focus -- so a title box opened on a pane that is not
            // focused would rename the focused one instead, and look right
            // doing it.
            prompt::request_title(action.as_i32(), target_surface(&target));
            true
        }

        // **Implemented (task 648).** This used to refuse: libghostty's C API
        // had no inspector *renderer* outside Apple's `ghostty_inspector_metal_*`,
        // which sit inside `#ifdef __APPLE__` in `include/ghostty.h`. It now
        // also has `ghostty_inspector_opengl_init/_render/_shutdown`
        // (`src/apprt/embedded.zig`'s `Inspector.initOpenGL`/`renderOpenGL`),
        // and `inspector.rs` is this host's side of them: its own `HWND`, its
        // own WGL context -- never the renderer thread's, see `DRAW_ON_PAINT`'s
        // doc comment above -- forwarding to the ten platform-neutral
        // `ghostty_inspector_*` entry points.
        //
        // The payload is `ghostty_action_inspector_e` (toggle/show/hide),
        // read via `as_i32()` and passed through rather than treated as a
        // bare "open": `INSPECTOR_HIDE` closes one that is open, and
        // `INSPECTOR_TOGGLE` (the keybind's usual mode) has to know which.
        ffi::ACTION_INSPECTOR => {
            let Some(s) = target_surface(&target) else {
                // process-wide: an inspector belongs to one surface, and an
                // action naming no surface has none to open
                plogf!("[action] inspector requested with no target surface; ignored");
                return false;
            };
            let Some(frame) = origin else {
                // process-wide: `origin_window` found no registered frame for
                // this surface, so there is no window this line could name
                plogf!("[action] inspector requested for a surface in no tracked window; ignored");
                return false;
            };
            wlogf!(frame, "[action] inspector requested, mode={}", action.as_i32());
            inspector::request(frame, s, action.as_i32());
            true
        }

        ffi::ACTION_READONLY => {
            let on = action.as_i32() != 0;
            // The tag is checked because the union only holds a surface: an
            // app-targeted action's `surface` field is not one, and recording
            // a per-surface fact against it would key the table on garbage.
            match target_surface(&target) {
                Some(s) => {
                    hud::on_readonly_for(s as usize, on);
                    alogf!(origin, "[action] readonly={} surface={:?}", on, s);
                }
                None => alogf!(origin, "[action] readonly={} with no surface (tag={}); dropped", on, target.tag),
            }
            true
        }

        ACTION_INITIAL_SIZE => {
            // `iw`/`ih` rather than `w`/`h`: `w` is the window below.
            let (iw, ih) = action.as_size();
            alogf!(origin, "[action] initial_size {}x{}", iw, ih);
            // **The window the surface is in.** `reset_window_size` resizes
            // one window back to what its own first surface asked for; one
            // copy for the process meant the second window remembered the
            // first one's size.
            match origin.and_then(tabs::window) {
                Some(mut w) if w.initial.is_none() => w.initial = Some((iw, ih)),
                Some(_) => {}
                // process-wide: the action names no window, so there is
                // nothing to record the size against
                None => plogf!("[action] initial_size names no window; not recorded"),
            }
            true
        }
        ACTION_CELL_SIZE => {
            let (w, h) = action.as_size();
            CELL_W.store(w, Ordering::Release);
            CELL_H.store(h, Ordering::Release);
            alogf!(origin, "[action] cell_size {}x{}", w, h);
            true
        }

        // The core knows the terminal cannot be smaller than a few cells, and
        // Win32 has a message for exactly that. macOS ignores this action and
        // constrains through AppKit instead, so there is no reference
        // implementation to copy.
        ACTION_SIZE_LIMIT => {
            let (min_w, min_h, max_w, max_h) = action.as_size_limit();
            // `WM_GETMINMAXINFO` is answered per frame, so the limit is
            // stored per frame. Shared, a limit derived from one window's
            // cell grid became the floor the other could not be dragged
            // below.
            match origin.and_then(tabs::window) {
                Some(mut w) => {
                    w.min_w = min_w;
                    w.min_h = min_h;
                    w.max_w = max_w;
                    w.max_h = max_h;
                }
                // process-wide: the action names no window to limit
                None => plogf!("[action] size_limit names no window; not applied"),
            }
            alogf!(
                origin,
                "[action] size_limit min {}x{} max {}x{} (0 max = unlimited)",
                min_w, min_h, max_w, max_h
            );
            true
        }

        ACTION_SET_TITLE => {
            // **`is_explicit` now says which of two callers this is** (task
            // 540): a plain OSC 0/2 report, or `set_surface_title` -- an
            // agent or a person explicitly naming this terminal, which
            // `src/apprt/action.zig`'s `SetTitle.explicit` doc comment says
            // should get the same protection from being overwritten that
            // `set_tab_title`'s explicit rename already gets below. Before
            // this, every `set_title` was queued as `explicit: false`
            // regardless of what core sent, which is what a real run
            // confirmed: `set_surface_title` set a name that a plain shell
            // OSC then silently overwrote a moment later.
            let (title, is_explicit) = action.as_cstr_with_explicit();
            if let Some(t) = title {
                let t = t.to_string_lossy().to_string();
                alogf!(origin, "[action] set_title {:?} explicit={}", t, is_explicit as u8);
                // **Through `wintitle`, and not to `HWND_G`.** Two things
                // were wrong with writing the caption here. The window was
                // the *first* one (`HWND_G`), so a title announced in the
                // second window renamed the first; and it went straight to
                // the caption, so it overwrote whatever `set_window_title`
                // had been asked to put there -- at the next prompt, which
                // is far enough from the rename to look unrelated.
                //
                // **Not written here at all now** (task 1600 ③): the caption
                // is the terminal in front's, and this title may be from one
                // behind it. The queued `SetTabTitle` records it on its pane,
                // and `tabs::sync_caption` puts it up if that pane is in front.
                match origin {
                    Some(_) => {}
                    // process-wide: an app-targeted title names no window, so
                    // there is no caption this could belong to
                    None => plogf!(
                        "[title] set_title {:?} names no window (target tag={});                          no caption changed",
                        t,
                        target.tag
                    ),
                }
                // The window title and the tab label track the same string
                // until something calls set_tab_title with its own.
                //
                // **The tab half is per surface.** The window's caption is
                // genuinely the window's -- whichever terminal is in front
                // names it -- but the tab label belongs to the tab this came
                // from, and that is not always the tab in front.
                match target_surface(&target) {
                    Some(s) => {
                        queue_from(
                            origin,
                            // **Read from `is_explicit`, not hard-coded.**
                            // `false` is still right for a plain OSC 0/2
                            // report -- "the program calls itself this, and
                            // it is only a default for tabs nobody has
                            // named" is still true for that case. It is no
                            // longer true unconditionally: `set_surface_title`
                            // sends this same action with `is_explicit: true`,
                            // and that case needs the same protection
                            // `set_tab_title` below already gets.
                            Op::SetTabTitle { surface: s as usize, title: t, explicit: is_explicit },
                            "set_title action",
                        );
                    }
                    None => alogf!(origin, "[action] set_title with no surface (tag={}); tab label unchanged", target.tag),
                }
            }
            true
        }
        // **Per surface, and this is the arm that makes "reopen" land in the
        // right directory.** Using the active tab here would file tab A's
        // directory against tab B -- and nothing would show it until a
        // reopened tab started somewhere the user had never been.
        ffi::ACTION_PWD => {
            let Some(cwd) = action.as_cstr().map(|c| c.to_string_lossy().to_string()) else {
                return true;
            };
            match target_surface(&target) {
                Some(s) => {
                    let attached = tabs::set_cwd_for_surface(s, cwd.clone());
                    // `attached=0` is not a failure: `pwd` arrives from inside
                    // `surface_new`, before the tab exists, and is held until
                    // it does. It is logged because "held" and "lost" would
                    // otherwise look the same.
                    alogf!(origin, "[action] pwd {:?} surface={:?} attached={}", cwd, s, attached as u8);
                }
                None => alogf!(origin, "[action] pwd {:?} with no surface (tag={}); dropped", cwd, target.tag),
            }
            true
        }

        // **Per surface, and it used to drop the target.** A program in a
        // background tab -- a build printing its progress into the title --
        // renamed whichever tab was in front instead of its own. The guard
        // added for user-named tabs made that worse rather than better: the
        // stray title could then be refused by the *front* tab's override,
        // leaving the background tab's name permanently stale with nothing
        // reporting either half.
        ACTION_SET_TAB_TITLE => {
            if let Some(t) = action.as_cstr() {
                let t = t.to_string_lossy().to_string();
                alogf!(origin, "[action] set_tab_title {:?}", t);
                match target_surface(&target) {
                    Some(s) => {
                        queue_from(
                            origin,
                            Op::SetTabTitle { surface: s as usize, title: t, explicit: true },
                            "set_tab_title action",
                        );
                    }
                    None => alogf!(origin, "[action] set_tab_title with no surface (tag={}); dropped", target.tag),
                }
            }
            true
        }
        // **Read off `target`, not off the active tab.** Every other action
        // here queues an `Op` that lands on whichever tab is active when the
        // queue runs, which is right for a title the focused shell just set.
        // A mark is different: it can be made on a terminal that is not in
        // front -- from the tab strip's own right-click menu, or by a
        // supervisor elsewhere -- and applying it to the active tab would put
        // the tick on the wrong row while looking entirely normal.
        //
        // Done inline rather than queued because it touches no window: it
        // writes two fields under the same lock every `Op` would have taken.
        ffi::ACTION_POLTERGEIST_MARK => {
            let (role, shielded, held, may_authorise, worker_mentions) =
                action.as_poltergeist_mark();
            // **Resolved once and passed on.** This arm knew which terminal
            // the mark was for and told nobody: `set_mark_for_surface` got it,
            // the notification below did not, and so the menu's own line could
            // not say which terminal -- or which window -- it was about. The
            // surface was here the whole time.
            let surface = target_surface(&target);
            // **Read inside the callback, while the strings are alive.** The
            // header gives `key` and `name` for the duration of this call and
            // no longer; a port that stored the pointers would see nothing go
            // wrong until the next frame.
            // It tells nobody anything: the terminal is `surface`, resolved
            // above, and it goes with the result into `set_persona_for_surface`.
            // carries no terminal: it decodes this action's payload, nothing more
            let persona = unsafe { personas::persona_from_mark(&action) };
            if persona.is_none() {
                // process-wide: the core says this pointer is never null, so
                // this is a bug on that side rather than a state. Drawn as
                // "never chosen", which is the safe reading, and said out
                // loud so the two do not become one picture.
                // absence: proves nothing -- silent on every healthy build.
                plogf!("[persona] the mark carried no persona; the core says that cannot happen");
            }
            let found =
                surface.is_some_and(|s| {
                    tabs::set_persona_for_surface(s, persona);
                    tabs::set_mark_for_surface(
                        s,
                        role as u8,
                        shielded,
                        held,
                        may_authorise,
                        worker_mentions,
                    )
                });
            // The surface's own right-click menu wants the same three bits.
            // It reads them back out of `tabs::mark_for_surface`; this call
            // is the notification that they changed, not a second copy.
            crate::ctxmenu::on_poltergeist_mark(
                surface.unwrap_or(std::ptr::null_mut()),
                role,
                shielded,
                held,
            );
            alogf!(
                origin,
                "[action] poltergeist_mark role={} shielded={} authorise={} mentions={} surface={:?} matched={}",
                role, shielded, may_authorise, worker_mentions, target.surface, found
            );
            true
        }

        // What a person has marked on one terminal (task 1700): its colour,
        // whether workers may start in it, and its tab's flag. Inline for the
        // reason the mark is: it names its surface and touches no window.
        ffi::ACTION_POLTERGEIST_PANE => {
            let surface = target_surface(&target);
            let Some((color, workers, flag)) = action.as_poltergeist_pane() else {
                // not-gated: a value outside its enum is a core this host
                // does not match, said once per push and never drawn.
                alogf!(origin, "[action] poltergeist_pane with a value outside its enum; not taken surface={:?}", target.surface);
                return true;
            };
            let told = surface.map(|s| tabs::set_pane_for_surface(s, color, workers, flag));
            alogf!(
                origin,
                "[action] poltergeist_pane color={} workers={:?} flag={:?} surface={:?} told={:?}",
                color.name(), workers, flag, target.surface, told
            );
            true
        }

        // An agent asking, through the tool surface, for a tab or a window to
        // go. **The arm's whole substance is in the out parameter**: the core
        // reads `result` back the moment this returns and turns it into what
        // the agent is told, so a close that does not write is a terminal that
        // vanished while its asker was told nothing happened. See
        // `polterclose.rs`.
        ffi::ACTION_POLTERGEIST_LAYOUT => layout::perform(&action, target_surface(&target)),

        ffi::ACTION_POLTERGEIST_CLOSE => {
            polterclose::perform(&action, target_surface(&target))
        }

        // **The core asking a question only this side can answer.** It places
        // a supervisor's worker terminals against a budget, and the budget
        // needs to know how full the supervisor's tab already is -- which the
        // core cannot see, because nothing there knows which surfaces share a
        // tab. So it hands over a cell and reads what goes in it.
        //
        // ⚠️ **Leaving the cell alone is a real answer**, and the honest one:
        // it arrives zero, and a tab holding the target holds at least that
        // terminal, so zero can only mean "not answered". The core falls back
        // to opening a tab when it reads zero. **That branch has a permanent
        // user** -- GTK does not implement this action at all -- so it is a
        // path with traffic, not a defensive one.
        ffi::ACTION_POLTERGEIST_TAB_PANES => {
            let cell = action.as_poltergeist_tab_panes();
            if cell.is_null() {
                alogf!(origin, "[action] poltergeist_tab_panes: no result cell; not answered");
                return false;
            }
            let Some(s) = target_surface(&target) else {
                alogf!(
                    origin,
                    "[action] poltergeist_tab_panes with no surface (tag={}); not answered",
                    target.tag
                );
                return false;
            };
            match tabs::panes_in_tab_of_surface(s) {
                Some(n) => {
                    // The count is what this host knows; what it is *for* is
                    // decided in the core, and deliberately not here.
                    unsafe { cell.write(n as u32) };
                    alogf!(origin, "[action] poltergeist_tab_panes surface={:?} -> {}", s, n);
                    true
                }
                None => {
                    alogf!(
                        origin,
                        "[action] poltergeist_tab_panes surface={:?}: in no tab; not answered",
                        s
                    );
                    false
                }
            }
        }

        // **Hide every terminal window, or bring back the ones we hid.** An
        // action about the *set* of windows, so it lives with the other two in
        // `winnav.rs` rather than resolving a target here -- and it is
        // deliberately not queued through a frame: `queue_from` needs a window
        // to post to, and this action's whole subject is that there may be
        // several or that none of them should be in front.
        //
        // Answers what it did rather than a bare `true`: "there were no
        // windows" and "nothing was hidden" are real outcomes, and an action
        // that did nothing was not performed.
        ffi::ACTION_TOGGLE_VISIBILITY => {
            // The same shape as `close_all` one arm below: naming one window
            // would be picking a subject this action does not have, and the
            // per-window lines come from inside it, one for each window that
            // actually moved.
            // carries no terminal: its subject is every window there is
            let did = winnav::toggle_visibility();
            alogf!(origin, "[action] toggle_visibility -> {}", did);
            did
        }

        ACTION_COPY_TITLE_TO_CLIPBOARD => {
            alogf!(origin, "[action] copy_title_to_clipboard");
            queue_from(origin, Op::CopyTitleToClipboard, "copy_title_to_clipboard action")
        }

        // **A named working directory is honoured, or nothing is split.**
        //
        // The core places a supervisor's worker terminals as splits, each in
        // a directory of its own -- and a split that quietly started in the
        // parent's directory would tell the caller it got what it asked for.
        // This host can always honour it (`create_pane` takes a `NewTab`, and
        // `NewTab` carries a `cwd`), so the only refusal here would be a
        // queue that would not take the work.
        //
        // ⚠️ **Answered before the op runs**, because the op is queued to the
        // window thread and this call has to return a verdict now. What the
        // answer claims is "this host will split, in the directory asked
        // for", which is decided here.
        ACTION_NEW_SPLIT => {
            let (dir, cwd, result) = action.as_new_split();
            alogf!(
                origin,
                "[action] new_split dir={} cwd={}",
                dir,
                cwd.as_deref().unwrap_or("(inherited)")
            );
            // **The pane the action named, not the one with focus.**
            // A keybinding names the surface it came from, which is the
            // focused one, so this is the same answer on that path -- one
            // route, not two. It is different exactly where it has to be:
            // a tool call naming a pane used to split whichever pane had
            // focus, and say in the log that it had split.
            let at = target_surface(&target).and_then(tabs::pane_id_of_surface);
            // **Refused now if it would be refused later.** The core reads
            // the answer the moment this returns: "will split" makes it
            // wait for a terminal in that tab, anything else makes it open
            // a tab instead and tell whoever asked. A split from the pane
            // shown in the control room used to be answered "will", queued,
            // and then refused when its turn came -- so a supervisor on
            // loan that asked for a worker was told one had been opened and
            // nothing was (fourth run on a real machine, defect 1).
            if let Some(frame) = origin {
                let (answer, why) = tabs::split_answer(frame, at, !result.is_null());
                if !answer.will() {
                    alogf!(
                        origin,
                        "[split] refused when asked: {} -- not queued, and the core is not told it will split ({:?})",
                        why.unwrap_or_default(),
                        answer
                    );
                    // The verdict the core reads is `result`, which is left
                    // as it came. What this returns is what it returned
                    // when the same split was queued and refused later: a
                    // key that asked for it is still a key that was taken,
                    // not one to be typed into the terminal.
                    return true;
                }
            }
            let queued = queue_from(origin, Op::NewSplit(dir, cwd, at, !result.is_null()), "new_split action");
            if queued && !result.is_null() {
                // `ghostty_action_new_split_result_e`: 1 == SPLIT.
                unsafe { result.write(1) };
            }
            queued
        }
        // **These three name a pane for the same reason `new_split` does.**
        // They all acted on whichever pane had focus, so a tool call naming a
        // pane moved, resized or zoomed a different one and said it had
        // worked. `tabs::acting_pane` is the single rule they now share; a
        // keybinding lands on the same pane as before, because it names the
        // surface it came from and that surface is the focused one.
        ACTION_GOTO_SPLIT => {
            let v = action.as_i32();
            let at = target_surface(&target).and_then(tabs::pane_id_of_surface);
            alogf!(origin, "[action] goto_split {} from={:?}", v, at);
            queue_from(origin, Op::GotoSplit(v, at), "goto_split action")
        }
        ACTION_RESIZE_SPLIT => {
            let (amount, dir) = action.as_resize_split();
            let at = target_surface(&target).and_then(tabs::pane_id_of_surface);
            alogf!(origin, "[action] resize_split {} dir={} pane={:?}", amount, dir, at);
            queue_from(origin, Op::ResizeSplit(amount, dir, at), "resize_split action")
        }
        ACTION_EQUALIZE_SPLITS => {
            alogf!(origin, "[action] equalize_splits");
            queue_from(origin, Op::EqualizeSplits, "equalize_splits action")
        }
        ACTION_TOGGLE_SPLIT_ZOOM => {
            let at = target_surface(&target).and_then(tabs::pane_id_of_surface);
            alogf!(origin, "[action] toggle_split_zoom pane={:?}", at);
            queue_from(origin, Op::ToggleSplitZoom(at), "toggle_split_zoom action")
        }

        // **App-targeted by nature**, the same as `close_all_windows` below.
        // The core sends it with `.app` and nothing else, so `origin` is
        // always `None` and `queue_from` refuses every time -- which is what
        // it is for. `quick::request_toggle` finds a thread to run on instead
        // of a window to belong to; the note on it says why that is not the
        // same as picking a window.
        ACTION_TOGGLE_QUICK_TERMINAL => {
            // The quick terminal is one window for the whole process, and
            // this is the same fact that made `queue_from` the wrong question
            // here: there is no window to belong to, only a thread to run on.
            // carries no terminal: the action names no surface and the thing
            // it toggles is not per-terminal
            quick::request_toggle()
        }
        // **The directory the caller named, which this arm used to drop.**
        // `terminal_open` exists because a tab opened without one starts
        // wherever the asking terminal stands, and four jobs in four
        // directories cannot be set up that way -- so dropping it here
        // rebuilt exactly the defect that tool was written to avoid, and did
        // it silently, because the `starting in` line only exists where a
        // directory does.
        ACTION_NEW_TAB => {
            let cwd = action.as_new_tab_cwd();
            alogf!(
                origin,
                "[action] new_tab cwd={}",
                cwd.as_deref().unwrap_or("(inherited)")
            );
            // Where it goes and whether it comes in front is a rule both
            // hosts share (`rules::new_tab`). **A tab the application
            // itself asks for used to be refused here** -- it names no
            // surface, so there was no window to queue it against -- and
            // the control room starting a supervisor is exactly that.
            use polter_control_room::rules::{new_tab, Home, NewTab as To};
            // The request may name no surface at all (the application's own).
            // carries no terminal: it asks where the one control room is
            let facts = tabs::new_tab_facts();
            let asker = target_surface(&target).map(tabs::asker_facts);
            // Who wants it (task 1823), not whether an answer is wanted: the
            // control room's "Start" wants one and is the person's.
            let to = new_tab(asker, !action.as_new_tab_by_core(), facts.control_room.is_some(), facts.tabs_beside, facts.any_terminal_window);
            let behind = |frame: HWND| {
                tabs::post_op(frame, Op::NewTabWith(tabs::NewTab { cwd: cwd.clone(), behind: true, ..Default::default() }), "new_tab action");
                true
            };
            // carries no terminal: the window the person used last, for a
            // tab nobody's terminal asked for
            let front = tabs::overlay_frame();
            let done = match to {
                To::InFront(Home::Askers) => queue_from(origin, Op::NewTab(cwd.clone()), "new_tab action"),
                To::Behind(Home::Askers) => origin.is_some_and(behind),
                To::Behind(Home::ControlRooms) => facts.control_room.is_some_and(behind),
                // The core's, with the control room not in front (task 1823):
                // the window the person used last, behind.
                To::Behind(Home::Frontmost) => (!front.0.is_null()).then_some(front).is_some_and(behind),
                To::InFront(Home::Frontmost) | To::InFront(Home::ControlRooms) => {
                    queue_from((!front.0.is_null()).then_some(front), Op::NewTab(cwd.clone()), "new_tab action")
                }
                // No terminal window at all, and the control room is not
                // the tab in front (with it in front the rule answers
                // `Behind(ControlRooms)`). This host has no window-less
                // state to open one from: not opened, and the core is told.
                To::OwnWindow => false,
                To::Refused => false,
            };
            alogf!(origin, "[action] new_tab -> {:?} done={}", to, done);
            done
        }
        // **Posted, not queued** -- see `WM_ASK_CLOSE_TAB`. The window's
        // procedure asks (if anything in the tabs going is busy) and closes.
        ACTION_CLOSE_TAB => {
            let mode = action.as_i32();
            alogf!(origin, "[action] close_tab mode={}", mode);
            match origin {
                Some(frame) => unsafe {
                    windows::Win32::UI::WindowsAndMessaging::PostMessageW(
                        Some(frame),
                        WM_ASK_CLOSE_TAB,
                        WPARAM(mode as u32 as usize),
                        LPARAM(0),
                    )
                    .is_ok()
                },
                None => {
                    // process-wide: the action named no surface, so there is
                    // no window for this line to belong to -- which is the
                    // fact being reported
                    plogf!("[action] close_tab mode={}: the action names no window; nothing closed", mode);
                    false
                }
            }
        }
        ACTION_GOTO_TAB => {
            let v = action.as_i32();
            alogf!(origin, "[action] goto_tab {}", v);
            queue_from(origin, Op::GotoTab(v), "goto_tab action")
        }
        ACTION_MOVE_TAB => {
            let d = action.as_isize();
            alogf!(origin, "[action] move_tab {}", d);
            queue_from(origin, Op::MoveTabBy(d), "move_tab action")
        }

        ACTION_TOGGLE_FULLSCREEN => {
            alogf!(origin, "[action] toggle_fullscreen mode={}", action.as_i32());
            queue_from(origin, Op::ToggleFullscreen, "toggle_fullscreen action")
        }
        ACTION_TOGGLE_MAXIMIZE => {
            alogf!(origin, "[action] toggle_maximize");
            queue_from(origin, Op::ToggleMaximize, "toggle_maximize action")
        }
        ACTION_RESET_WINDOW_SIZE => {
            alogf!(origin, "[action] reset_window_size");
            queue_from(origin, Op::ResetWindowSize, "reset_window_size action")
        }

        ACTION_RENDERER_HEALTH => {
            alogf!(origin, "[action] renderer_health (payload[0]={})", action.payload[0]);
            true
        }
        ACTION_PRESENT_TERMINAL => {
            alogf!(origin, "[action] present_terminal");
            match target_surface(&target) {
                Some(s) => queue_from(origin, Op::PresentTerminal(s as usize), "present_terminal action"),
                None => {
                    // process-wide: the action named no surface, which is the report
                    plogf!("[action] present_terminal names no terminal; nothing presented");
                    false
                }
            }
        }
        // **Per surface, because a pointer shape is about one pane.** After a
        // split the pointer is over exactly one of them, and a shape stored
        // once for the process would put the pane under the pointer's shape on
        // whichever pane redrew last.
        //
        // **Recording it is only half.** The pane's window class carries
        // `IDC_ARROW`, so `DefWindowProc` restores the arrow on the next mouse
        // message; `mouse::apply`, called from the pane's `WM_SETCURSOR`, is
        // what makes the recorded shape survive the pointer moving. See
        // `mouse.rs`.
        ACTION_MOUSE_SHAPE => {
            let shape = action.as_i32();
            match target_surface(&target) {
                Some(s) => {
                    let p = mouse::record_shape(s as usize, shape);
                    // **The fidelity is in the line, not implied by it.** A
                    // shape that fell back to the arrow and a shape that was
                    // mapped correctly are indistinguishable on screen.
                    alogf!(
                        origin,
                        "[action] mouse_shape {} ({}) -> {} [{}]",
                        shape, p.shape, p.cursor_name, p.fidelity.name()
                    );
                }
                None => alogf!(
                    origin,
                    "[action] mouse_shape {} with no surface (tag={}); dropped",
                    shape, target.tag
                ),
            }
            true
        }

        // `ghostty_action_mouse_visibility_e`: 0 visible, 1 hidden.
        //
        // **The post is the point.** Windows sends `WM_SETCURSOR` when the
        // pointer moves, and the core hides the pointer when the user *types*
        // -- so waiting for `WM_SETCURSOR` would hide it never while looking
        // like an implementation. The pane hides it on the thread that owns
        // the window, and only if the pointer is actually over that pane.
        ACTION_MOUSE_VISIBILITY => {
            let v = action.as_i32();
            let hidden = v == 1;
            match target_surface(&target) {
                Some(s) => {
                    mouse::record_visibility(s as usize, hidden);
                    let posted = match tabs::pane_hwnd_of_surface(s) {
                        Some(pane) => unsafe {
                            PostMessageW(
                                Some(pane),
                                mouse::WM_POLTER_MOUSE_VISIBILITY,
                                WPARAM(0),
                                LPARAM(0),
                            )
                            .is_ok()
                        },
                        // The quick terminal's surface is not a pane, so there
                        // is no pane window to post to. Its shape still
                        // follows -- `tabs::surface_of` falls through to it --
                        // and only this immediate hide is out of reach.
                        None => false,
                    };
                    alogf!(
                        origin,
                        "[action] mouse_visibility {} (hidden={}) posted={}",
                        v, hidden as u8, posted as u8
                    );
                }
                None => alogf!(
                    origin,
                    "[action] mouse_visibility {} with no surface (tag={}); dropped",
                    v, target.tag
                ),
            }
            true
        }
        ACTION_RING_BELL => {
            alogf!(origin, "[action] ring_bell");
            true
        }
        // **The core telling us what it just applied.** Never a file read:
        // this is performed from inside `ghostty_app_update_config`, so a
        // reload here would call that again and the recursion has nothing to
        // stop it. It shared an arm with `reload_config` until the reload was
        // real, at which point one arm could no longer mean both.
        // payload-unused: the payload is a handle to the config the core has
        // just built, and this host does not read config through a handle --
        // `reload::on_config_change` re-reads the document, which is the one
        // place that knows what to do with a change. Taking the handle here
        // would be a second reader of one fact.
        ACTION_CONFIG_CHANGE => {
            // The config is one document for the process, and a per-window
            // notification here would invite a second, per-window copy of a fact
            // there is only one of.
            // **The app's own carries the config with light or dark chosen**
            // (`App.updateConfig`); its background is what the chrome takes
            // from now on (task 1778). Read here, while the pointer is good.
            if target_surface(&target).is_none() {
                // carries no terminal: the app's applied config is one for every window
                crate::divider::note_applied_config(action.as_config_change());
            }
            // carries no terminal: a reload is not about a surface, even when a
            // surface's keybinding is what asked for it
            reload::on_config_change();
            alogf!(origin, "[action] config_change");
            true
        }
        // **The core asking us to go and read.** «重载配置» and ctrl+shift+,
        // both arrive here. The work is posted to the thread that owns
        // windows -- `cb_action` is on whichever thread the core is on, and
        // both `App.updateConfig` and the handle swap are that thread's.
        ACTION_RELOAD_CONFIG => {
            let soft = action.as_reload_soft();
            let surface = target_surface(&target);
            let posted = reload::request(soft, surface.unwrap_or(std::ptr::null_mut()));
            alogf!(
                origin,
                "[action] reload_config soft={} surface={:?} posted={}",
                soft as u8, surface, posted as u8
            );
            posted
        }
        ACTION_SHOW_CHILD_EXITED => {
            alogf!(origin, "[action] show_child_exited");
            // The host has no child-exit notice to show: this action is
            // not performed here and must not tell the core it was.
            false
        }

        // **A second top-level window.** Queued rather than made here for the
        // reason every window-making action is queued: this arrives on
        // whichever thread the core is on, and creating a window off the
        // thread that owns them is undefined in Win32.
        //
        // **This is also the row `文件 ▸ 新建窗口` has always sent.** The menu
        // dispatches core actions by name, so wiring the action wires the
        // menu -- there is no second path to forget, which is the asymmetry
        // that made three of the four *close* routes look complete.
        ACTION_NEW_WINDOW => {
            // **Tagged with the window that asked**, which is the only window
            // this line can be about: the new one does not exist yet. When
            // the action is app-targeted there is no asking window either,
            // and the line says that rather than naming a plausible one.
            //
            // **Unless a control room is the one asking** (task 1439). A key
            // pressed on the panel goes to the core with no surface, the
            // binding is app-scoped, and the action comes back for the app:
            // nobody's. The window whose panel had the key is known for the
            // length of that call, and it is the one that asked.
            // carries no terminal: this *asks* which window it is -- there
            // is no surface to pass, which is the whole reason for asking.
            let asked_from_panel = if origin.is_none() { control_room_keys::asking() } else { None };
            match (origin, asked_from_panel) {
                (Some(from), _) => wlogf!(from, "[action] new_window requested"),
                (None, Some(from)) => wlogf!(from, "[action] new_window requested (target tag={}: no surface; asked by a key on this window's control room)", target.tag),
                // process-wide: an app-targeted action names no window, and
                // the window it is about to make does not exist yet
                (None, None) => plogf!("[action] new_window requested (target tag={})", target.tag),
            }
            queue_from(origin.or(asked_from_panel), Op::NewWindow, "new_window action")
        }

        // **The window comes from the action's own target.** The stand-in
        // that used to be here read `frame_hwnd()` and said so in a comment:
        // "the line is true because there is only one window for it to be
        // true of". It is not true any more. This is the route the command
        // palette and the key bindings take, so with two windows open the
        // stand-in would close **the first** window every time, whichever one
        // the person was looking at -- and a single-window test passes either
        // way, which is exactly what the old comment predicted about itself.
        // **App-targeted, so it is not `close_window`'s arm any more** -- see
        // `WM_ASK_QUIT`. The window it is posted to only hosts the question;
        // what goes is every window.
        ACTION_QUIT => {
            // carries no terminal: `quit` is about every window; this only
            // picks one to hold the question when the action named none
            let frame = origin.or_else(|| winid::all().into_iter().next());
            match frame {
                Some(frame) => unsafe {
                    alogf!(Some(frame), "[action] quit (target tag={}) -> asking on this window", target.tag);
                    windows::Win32::UI::WindowsAndMessaging::PostMessageW(Some(frame), WM_ASK_QUIT, WPARAM(0), LPARAM(0))
                        .is_ok()
                },
                None => {
                    // process-wide: there is no window at all, which is the fact
                    plogf!("[action] quit with no window open; nothing to close");
                    false
                }
            }
        }
        ACTION_CLOSE_WINDOW => {
            let owner = if target.tag == ffi::TARGET_SURFACE {
                tabs::frame_of_surface(target.surface)
            } else {
                // `TARGET_APP`: the union holds no surface (see ffi.rs), so
                // there is genuinely no window in this message. Reading the
                // field anyway is how a per-window fact gets recorded against
                // a pointer that names nothing.
                None
            };
            match owner {
                Some(frame) => {
                    // **The control room's unsaved work is asked about
                    // first** (task 3492): this action destroys the frame
                    // without going through the X's `close_all_tabs_of_asking`
                    // path, so the one pre-check every close entry uses is
                    // called here too. Cancel declines the action and leaves
                    // the window, its tabs and the draft untouched.
                    if tabs::has_control_room_tab(frame) && !crate::control_room::may_close_control_room(frame) {
                        alogf!(origin, "[action] close_window declined: the control room has unsaved work");
                        false
                    } else {
                        winid::close_requested(frame, winid::CloseVia::CoreCloseWindow);
                        alogf!(origin, "[action] close_window/quit tag={} -> w{}", action.tag, winid::of(frame));
                        // **The same terminus as the other three.** This route
                        // used to call `window_finished` directly, which recorded
                        // the window as gone and quit without ever destroying it
                        // -- indistinguishable from correct while there was one
                        // window and `PostQuitMessage` took the window down
                        // anyway.
                        winid::close_window_now(frame);
                        true
                    }
                }
                None => {
                    // **Refused, not guessed.** Closing "the first window"
                    // because this one did not say which is a wrong answer
                    // that looks like a working feature; returning false is
                    // what the core does with any action a host declines, and
                    // it leaves a line saying why.
                    // process-wide: the action named no window, which is the fact being reported
                    plogf!(
                        "[action] close_window/quit tag={} names no window (target tag={}); \
                         nothing closed",
                        action.tag,
                        target.tag
                    );
                    false
                }
            }
        }
        // ---- The terminal-semantics and appearance batch (task 273).
        //
        // **Each of these is a fact the terminal produced, and every one of
        // them was falling through to `_ => false` before this.** That arm
        // logs the tag and nothing else, so the whole of what a person saw
        // when a program set its background, reported progress, or asked for
        // a notification was: nothing, and a number in a log.
        //
        // The work is in a module per subject rather than inline here.
        // `cb_action` is edited by everyone and merged constantly; a body in
        // this file is a conflict, and a call is a line.

        // A link. **The kind decides whether it may be opened at all** --
        // `osc8` means whatever is running in the terminal chose the target.
        ffi::ACTION_OPEN_URL => {
            let (kind, url) = action.as_open_url();
            links::on_open_url(origin, kind, url)
        }

        // OSC 9 / OSC 777: something wants to be noticed while the person is
        // looking elsewhere.
        //
        // Which terminal raised it and the group the core puts it in are
        // asked now, on this thread, as it is raised: a click on it goes to
        // the control room at that group, or to the terminal when it has
        // none (task 1538).
        ffi::ACTION_DESKTOP_NOTIFICATION => {
            let (title, body) = action.as_desktop_notification();
            notify::on_notification(origin, target_surface(&target), title, body)
        }

        // OSC 9;4: a bar on this window's taskbar button.
        ffi::ACTION_PROGRESS_REPORT => {
            let (state, pct) = action.as_progress_report();
            taskbar::on_progress(origin, state, pct)
        }

        // A command ended. Long, and the window is not in front: flash it.
        ffi::ACTION_COMMAND_FINISHED => {
            let (code, duration) = action.as_command_finished();
            taskbar::on_command_finished(origin, code, duration)
        }

        // OSC 10/11/12. **The surface travels with it**, not just the window:
        // with a split, one pane changing its background says nothing about
        // the other, and the frame is around both.
        ffi::ACTION_COLOR_CHANGE => {
            let (kind, r, g, b) = action.as_color_change();
            termcolor::on_color_change(origin, target_surface(&target), kind, r, g, b)
        }

        // The pointer is over a link, or has just left one. **The core owns
        // what counts as a link**; the host paints the last thing it was told
        // and must never start detecting them itself -- a second opinion would
        // differ on exactly the URLs that are hard.
        //
        // **`target_surface(&target)` is spelled out here rather than hidden
        // behind a helper, and that is not style.**
        // `windows/tools/notification-carries-the-terminal.py` decides whether
        // an arm is even in scope by looking for that call as *text*; an arm
        // that resolves the surface through a helper is invisible to it, and
        // an arm the gate cannot see reads exactly like an arm that passed.
        // The first version of this arm did that, and it cost the gate two of
        // the three arms in this batch.
        ffi::ACTION_MOUSE_OVER_LINK => {
            let url = action.as_mouse_over_link();
            let surface = target_surface(&target).map(|s| s as usize).unwrap_or(0);
            hud::on_hover_link(surface, url)
        }

        // Where this surface is in its scrollback. Painted as an indicator
        // over the pane's right edge -- the note at the top of `hud.rs` says
        // why it cannot be dragged, and why the pane does not get a
        // `WS_VSCROLL` of its own.
        ffi::ACTION_SCROLLBAR => {
            let (total, offset, len) = action.as_scrollbar();
            let surface = target_surface(&target).map(|s| s as usize).unwrap_or(0);
            hud::on_scrollbar(surface, total, offset, len)
        }

        // The selection changed. **Announced against the surface's own tab**,
        // not the active one: a program in a background tab can change a
        // selection, and naming the focused tab would be wrong in a way that
        // reads as entirely normal.
        //
        // Written with `if let` rather than a nested `match`: the arms of this
        // function are read by a parser (`windows/tools/lib/cb_action.py`), and a
        // `match` inside an arm puts arms in front of it that are not
        // `cb_action`'s.
        ffi::ACTION_SELECTION_CHANGED => {
            if let (Some(f), Some(s)) = (origin, target_surface(&target)) {
                uia::selection_changed(f, s);
                true
            } else {
                // process-wide: the action named no surface, so there is no
                // terminal whose selection this could be about
                plogf!("[action] selection_changed names no surface; nothing announced");
                false
            }
        }

        // ---- task 272: the window/tab/edit batch ----

        // **Undo means one thing on this host: put back the tab you closed.**
        // macOS routes this into an `NSUndoManager` that several features
        // register with; this host records exactly one kind of undoable event
        // (`reopen.rs`), so this arm is the whole of it rather than a
        // dispatcher. `reopen_last` answers false on an empty stack, and that
        // false is the honest one -- the core asked for an undo and none
        // happened.
        ffi::ACTION_UNDO => match origin {
            Some(frame) => {
                let ok = reopen::reopen_last(frame);
                wlogf!(frame, "[action] undo -> reopen {}", ok as u8);
                ok
            }
            None => {
                // process-wide: the action named no window, and a reopened
                // tab has to land in one -- see `reopen_last`'s own note on
                // why the opener is handed the window that asked
                plogf!("[action] undo names no window (target tag={}); nothing reopened", target.tag);
                false
            }
        },

        // The other half of the pair. See the `REDO` note in `reopen.rs` for
        // why it is a second stack rather than a cursor into the first, and
        // for what neither half covers.
        ffi::ACTION_REDO => {
            // **The window that asked**, the same argument its twin `undo`
            // above has always taken. `None` is handled inside: with no
            // window the preference has nothing to prefer and the newest
            // entry anywhere is the only answer left, which is what this used
            // to do unconditionally.
            let ok = reopen::redo_last(origin.unwrap_or_default());
            // The notification in this arm is the call above; this one is a
            // statistic for the log line, and it is on no bill for that reason.
            // carries no terminal: a stack depth and its limit, one pair for the
            // whole process
            let (deep, limit) = reopen::redo_depth();
            alogf!(origin, "[action] redo -> {}; stack {}/{}", ok as u8, deep, limit);
            ok
        }

        // **App-targeted by nature**, so it does not go through `origin`:
        // there is no one window this is about. `winnav::close_all` takes the
        // list once and sends every window through the same terminus
        // `close_window` uses.
        ffi::ACTION_CLOSE_ALL_WINDOWS => {
            // process-wide: the action is about every window, so naming one
            // would be picking a subject it does not have
            plogf!("[action] close_all_windows (target tag={})", target.tag);
            // **One question before any window goes** (task 3492): the
            // control room's unsaved work, asked through the same guard
            // every other close entry uses. Cancel leaves every window.
            // carries no terminal: its subject is every window there is, and
            // it finds the one holding the control room itself
            if !tabs::may_close_all_windows() {
                // process-wide: the action is about every window, and this
                // line says the close of all of them was declined
                plogf!("[action] close_all_windows declined: the control room has unsaved work");
                false
            } else {
                // Naming one window here would name the one that happened to ask,
                // which is not what is being closed.
                // carries no terminal: its subject is every window there is, and it
                // goes and asks the window registry for them itself
                winnav::close_all()
            }
        }

        // `ghostty_action_goto_window_e`: 0 previous, 1 next.
        ffi::ACTION_GOTO_WINDOW => {
            let dir = action.as_i32();
            let ok = winnav::goto(origin, dir);
            alogf!(origin, "[action] goto_window dir={} -> {}", dir, ok as u8);
            ok
        }

        // **The window's caption, not the tab's label** -- `set_tab_title` is
        // the other one and they are deliberately separate arms.
        //
        // The core's own documentation of this binding is inconsistent and
        // was not followed blindly: `Binding.zig` says "If the title is
        // empty, the *tab* title override is cleared" and marks it "Only
        // implement on Linux", while `action.zig` calls it "the window title
        // override for the target's tab". GTK -- the only apprt that
        // implements it -- sets the *window*'s override and treats an empty
        // string as a clear (`application.zig`'s `setWindowTitle`). That is
        // what this follows, because it is the behaviour that exists rather
        // than the sentence that describes it.
        ffi::ACTION_SET_WINDOW_TITLE => {
            let Some(t) = action.as_cstr().map(|c| c.to_string_lossy().to_string()) else {
                alogf!(origin, "[action] set_window_title with no string; nothing changed");
                return false;
            };
            match origin {
                Some(frame) => {
                    let ok = wintitle::set_override(frame, &t);
                    // The notification in this arm is the call above, and that one
                    // does take the frame.
                    // carries no terminal: two counts across every window, read for
                    // the log line
                    let (tracked, overridden) = wintitle::depth();
                    wlogf!(
                        frame,
                        "[action] set_window_title {:?} -> {}; {} of {} window(s) overridden",
                        t,
                        ok as u8,
                        overridden,
                        tracked
                    );
                    ok
                }
                None => {
                    // process-wide: a window title with no window is not a
                    // thing that can be applied anywhere
                    plogf!(
                        "[action] set_window_title {:?} names no window (target tag={}); dropped",
                        t,
                        target.tag
                    );
                    false
                }
            }
        }

        // **Resolved to a tab identity here and queued.** The action names a
        // surface; which tab that surface is in is a question only this side
        // can answer, and answering it later -- in the queue, after other ops
        // have run -- would answer it about a different tab set.
        ffi::ACTION_MOVE_TAB_TO_NEW_WINDOW => {
            let tab = target_surface(&target).and_then(tabs::tab_of_surface).map(|(_, id)| id);
            match (origin, tab) {
                (Some(frame), Some(id)) => {
                    wlogf!(frame, "[action] move_tab_to_new_window {:?}", id);
                    queue_from(origin, Op::MoveTabToNewWindow { tab: id }, "move_tab_to_new_window action")
                }
                _ => {
                    alogf!(
                        origin,
                        "[action] move_tab_to_new_window: no tab for this target (tag={}); \
                         nothing moved",
                        target.tag
                    );
                    false
                }
            }
        }

        // ---- task 281: five, answered by name, and refused (was six until 648) ----
        //
        // **A refusal with a sentence, because the alternative is a number.**
        // Falling through to `_ =>` gets `[action] tag=30 is not implemented
        // by this host`, and from that line nobody can tell "this platform
        // has no such thing" from "nobody has built it yet" -- which are the
        // two answers a person filing a bug needs told apart. `ACTION_INSPECTOR`
        // used to answer this way for as long as there was an inspector
        // question; task 648 built the renderer that question was blocked on
        // (see the comment on that arm), and `ACTION_RENDER_INSPECTOR` left
        // with it, so this is five now, not six.
        //
        // **`false`, and that is the honest answer**: the core asked for
        // something and it did not happen. `action-arms-act.py` polices the
        // other direction -- an arm that answers `true` and does nothing --
        // and none of these does that.
        //
        // **They are still reachable, which is why they are worth writing.**
        // Four of the five are hidden from the command palette now
        // (`palette.rs`'s `UNAVAILABLE`), but a palette row is not the only
        // door: a keybinding reaches them, and so does
        // `src/poltergeist/actions.zig`'s `selfSafeTag`, which lets an agent
        // aim them at a terminal with no row of any kind involved.

        // GTK's own debugger. `Binding.zig`: "Has no effect on macOS." There
        // is nothing here for it to open, and there never will be.
        // refuses: GTK's own debugger; this host is not GTK.
        ffi::ACTION_SHOW_GTK_INSPECTOR => {
            // process-wide: a fact about what this platform is, the same for
            // every window there will ever be
            plogf!(
                "[action] show_gtk_inspector: this host is not GTK. Not a missing feature -- \
                 the action names another toolkit's debugger."
            );
            false
        }

        // `AdwTabOverview`. `Binding.zig`: "only supported on Linux and when
        // the system's libadwaita version is 1.4 or newer".
        // refuses: `AdwTabOverview` is a GTK widget; this strip has no overview.
        ffi::ACTION_TOGGLE_TAB_OVERVIEW => {
            alogf!(
                origin,
                "[action] toggle_tab_overview: this host has no tab overview. The action is \
                 GTK's `AdwTabOverview`; an overview for this strip would be a new feature, \
                 not this action."
            );
            false
        }

        // GTK client-side decorations. `Binding.zig`: "Only implemented on
        // Linux." A borderless window here is possible and is a different
        // piece of work; saying so is the point of this arm.
        // refuses: GTK client-side decorations; this host does not draw its frame.
        ffi::ACTION_TOGGLE_WINDOW_DECORATIONS => {
            alogf!(
                origin,
                "[action] toggle_window_decorations: this host does not draw its own window \
                 frame. The action is GTK's client-side decorations; a borderless window here \
                 would be a new feature, not this action."
            );
            false
        }

        // **The inspector's two dependents, no longer both refusing.**
        // `ACTION_INSPECTOR` (29) above used to refuse because libghostty
        // published no inspector *renderer* outside Apple; task 648 built one
        // (see the comment on that arm), so `render_inspector` can now
        // actually arrive: the core raises it from `queueInspectorRender` in
        // `src/apprt/embedded.zig`, called from every `ghostty_inspector_*`
        // input callback `inspector.rs` forwards to -- a mouse move over an
        // open inspector fires this on the same call stack, synchronously,
        // on the thread that owns the window, which is why this arm can
        // invalidate the window directly rather than queuing.
        //
        // `ACTION_EXPORT_TERMINAL_IO` (32) below is a **different** dependent
        // (the inspector's own IO-log panel, `src/inspector/widgets/termio.zig`)
        // and still refuses -- it is not part of this task and gets no arm
        // yet, on purpose: it would be a claim this host cannot back up today.
        ffi::ACTION_RENDER_INSPECTOR => match target_surface(&target) {
            Some(s) => inspector::request_render(s),
            None => {
                // process-wide: same reasoning as ACTION_INSPECTOR above
                plogf!("[action] render_inspector requested with no target surface; ignored");
                false
            }
        },
        // refuses: the IO log lives in the inspector, which this host does not render.
        ffi::ACTION_EXPORT_TERMINAL_IO => {
            alogf!(
                origin,
                "[action] export_terminal_io: the terminal IO log lives in the inspector, \
                 which this host does not render -- see the `inspector` arm above. \
                 If this line ever appears, something built one."
            );
            false
        }

        // **Task 649.** This used to refuse: the host shipped no updater and
        // said so by name. `update.rs` now asks GitHub's releases API
        // directly -- no Sparkle-equivalent, no download, no install, only a
        // desktop notification when something newer exists. The main menu's
        // `检查更新…` row moved out of `HostGap` the same way at the same
        // time (`menu.rs`), and so did the palette's hidden entry
        // (`palette.rs`'s `UNAVAILABLE`).
        ffi::ACTION_CHECK_FOR_UPDATES => update::check(origin),

        // **`secure_input`, and it arrives without anybody pressing
        // anything.** `Surface.zig`'s `setPasswordInput` raises it whenever
        // the terminal enters or leaves a password prompt, so this is not a
        // menu row nobody clicks -- it happens to everybody who types `sudo`.
        // Until now it fell through to `_ =>` and produced `tag=46`.
        //
        // **An indication, not a protection.** macOS answers this by calling
        // `EnableSecureEventInput`; this host makes no equivalent call, and
        // `hud::on_secure_input` says at length what that means and why the
        // nearest Windows API (`SetWindowDisplayAffinity` with
        // `WDA_EXCLUDEFROMCAPTURE`) is task 296 rather than this one.
        ffi::ACTION_SECURE_INPUT => {
            let mode = action.as_i32();
            match target_surface(&target) {
                Some(s) => {
                    let on = hud::on_secure_input(s as usize, mode);
                    alogf!(
                        origin,
                        "[action] secure_input mode={} surface={:?} -> {}",
                        mode,
                        s,
                        if on { "on" } else { "off" }
                    );
                    // **Repaint the pane's pointer.** The shape is decided in
                    // `mouse.rs` and only consulted on `WM_SETCURSOR`, which
                    // does not arrive until the pointer moves -- so without
                    // this the pointer keeps the old shape while sitting still
                    // over a terminal that has just entered a password prompt.
                    mouse::resync(s as usize);
                    // **The other half of secure input on this platform.**
                    // macOS takes the keyboard away from every other process;
                    // Windows cannot, and what it can do is keep the window
                    // out of screen captures. `capture::sync` decides from
                    // *every* surface in this window, not just this one --
                    // see the note on it for why the off-switch is the half
                    // that can go wrong quietly.
                    capture::sync(origin.unwrap_or_default());
                    true
                }
                // Refused rather than applied to the focused surface. A
                // security-flavoured state put on the wrong terminal is worse
                // than one not put anywhere: the person would be looking at a
                // badge that is about somebody else's pane.
                None => {
                    alogf!(
                        origin,
                        "[action] secure_input mode={} with no surface (tag={}); dropped",
                        mode,
                        target.tag
                    );
                    false
                }
            }
        }

        // ---- task 301: the ones this host owes, answered by name ----
        //
        // **Owed, not refused, and the two markers are different on purpose.**
        // The refusals above say "this platform has no such thing"; these say
        // "not built here yet", and each names the task that carries it. Given
        // one marker for both, a deferred decision reads as an oversight and
        // gets picked up again with its reasoning thrown away -- and the
        // published capability count loses the only honest way to state its
        // third number.
        //
        // **They are here because a marker is not enough on its own.** Before
        // this, all of them fell through `_ =>` and produced `[action] tag=NN
        // is not implemented by this host` -- a bare number. The palette hides
        // some; a keybinding and `src/poltergeist/actions.zig`'s `selfSafeTag`
        // reach all of them.
        //
        // **There were four. `toggle_visibility` left this list in the same
        // merge that brought it here**, because task 302 built it -- which is
        // the list working as intended, and the reason the marker names a task
        // rather than merely saying "owed". `poltergeist_grouping` left the
        // same way in 650, for 581 -- two remain (285, 286).

        // **Implemented (task 581/650).** This used to defer: the host could
        // see which strip a surface was in (`tabs::panes_in_tab_of_surface`)
        // but had no stable key to name a *window* by -- an `HWND` is reused
        // the moment Windows destroys the window it named, and a key that
        // comes back for a different window is not a key. `WindowState` now
        // carries `id: u64` out of `take_id()`, the same never-reused counter
        // `TabId`/`PaneId` already used, so both halves of the grouping are
        // buildable the same way `poltergeist_tab_panes` above already is.
        //
        // ⚠️ **Leaving a cell alone is still a real answer.** `grouping_of_surface`
        // returns `None` for a surface in no tracked tab (the quick
        // terminal's), and that case still writes nothing -- zero stays zero,
        // and `terminal_list` reports null rather than a fabricated grouping.
        ffi::ACTION_POLTERGEIST_GROUPING => {
            let (window_cell, tab_cell, info_cell) = action.as_poltergeist_grouping();
            if window_cell.is_null() || tab_cell.is_null() {
                alogf!(origin, "[action] poltergeist_grouping: no result cell; not answered");
                return false;
            }
            let Some(s) = target_surface(&target) else {
                alogf!(
                    origin,
                    "[action] poltergeist_grouping with no surface (tag={}); not answered",
                    target.tag
                );
                return false;
            };
            // **Said when it is news, not every time it is asked** (task
            // 1544). The core asks this of every terminal each time it works
            // the control room out again -- twice a second with a chat tab
            // open -- and the answer is almost always the last one.
            let answer = tabs::grouping_of_surface(s);
            let news = grouping_answers().lock().map(|mut c| c.changed(s as usize, answer)).unwrap_or(true);
            match answer {
                Some((window, tab)) => {
                    unsafe {
                        window_cell.write(window);
                        tab_cell.write(tab);
                    }
                    // The tab's place in its strip and its title, when the
                    // core asked (task 1571: `terminal_list`'s `tab_index`
                    // and `tab_title`). Cut on a character, never inside one.
                    if !info_cell.is_null() {
                        if let Some((index, title)) = tabs::tab_info_of_surface(s) {
                            unsafe {
                                (*info_cell).index = index as u32;
                                let buf = (*info_cell).title;
                                let cap = (*info_cell).cap;
                                if !buf.is_null() && cap > 0 {
                                    let mut n = title.len().min(cap);
                                    while n > 0 && !title.is_char_boundary(n) {
                                        n -= 1;
                                    }
                                    std::ptr::copy_nonoverlapping(title.as_ptr(), buf, n);
                                    (*info_cell).len = n;
                                }
                            }
                        }
                    }
                    if news {
                        alogf!(
                            origin,
                            "[action] poltergeist_grouping surface={:?} -> window={} tab={} (said again only when it changes)",
                            s, window, tab
                        );
                    }
                    true
                }
                None => {
                    if news {
                        alogf!(
                            origin,
                            "[action] poltergeist_grouping surface={:?}: in no tracked tab; not answered (said again only when it changes)",
                            s
                        );
                    }
                    false
                }
            }
        }

        // An agent's screenshot request (screenshot.md §10.1): one JSON request
        // in, one JSON answer out, written into the core's own buffer. Listing
        // windows, capturing and annotating are answered before this returns;
        // a long screenshot answers "pending" and finishes on its own thread.
        ffi::ACTION_POLTERGEIST_SCREENSHOT => {
            // carries no terminal: the request says what to capture; the one
            // target that is a terminal is resolved from `target_surface`
            shot_agent::perform(&action, target_surface(&target))
        }

        // From the menu, the command palette, or the keybind pressed while a
        // terminal has the keyboard (the global hotkey and the mouse trigger
        // do not come through here; `shot.rs` owns those).
        ffi::ACTION_SCREENSHOT => {
            alogf!(origin, "[action] screenshot");
            // The pane the result is pasted into is the one with the keyboard
            // when the session opens, which `shot.rs` reads for itself -- the
            // same answer for the hotkey and the mouse trigger, which arrive
            // with no surface at all.
            // carries no terminal: a screenshot is of the screen, not of the
            // terminal that asked
            shot::from_action();
            true
        }

        // The snapshot changed. Fetched once for the whole host, on the
        // window's thread, and never on a timer: every window's tab strip
        // draws from it, so it is fetched whether or not the control room's
        // own tab is open.
        ffi::ACTION_CONTROL_ROOM_CHANGED => {
            // process-wide: the control room is one per process, and the
            // notice names no window. No line here: `control_room_source`
            // writes one per fetch, and several notices are one fetch.
            let rev = action.as_control_room_changed();
            // carries no terminal: the snapshot is the application's; what
            // the notice carries is the snapshot's `rev`, which goes along
            control_room_source::announce(rev);
            true
        }

        // The control room calling the person (task 1505): a tray balloon,
        // in this host's words, that goes to the control room when clicked.
        ffi::ACTION_CONTROL_ROOM_ALERT => {
            match action.as_control_room_alert() {
                // carries no terminal: the action is app-scoped -- it is about
                // a group, which is what the balloon's click goes to
                Some((kind, group, more, who, text)) => notify::on_control_room_alert(kind, group, more, who, text),
                None => {
                    // process-wide: the control room is one per process
                    plogf!("[action] control_room_alert with no alert; nothing shown");
                    false
                }
            }
        }

        // Go to the control room, opening it as the first tab of the window
        // in front when there is none. Queued: opening it makes a window.
        ffi::ACTION_TOGGLE_POLTERGEIST_CONTROL_ROOM => {
            // process-wide: there is one control room in the application;
            // the window in front is only where a new one would open
            //
            // carries no terminal: the action names none -- it is app-scoped
            // in the core -- and the window is the one in front
            let frame = tabs::overlay_frame();
            alogf!(origin, "[action] toggle_poltergeist_control_room -> queued for {}", winid::tag(frame));
            tabs::post_op(frame, tabs::Op::ToggleControlRoom, "toggle_poltergeist_control_room");
            true
        }

        // A whole tab moved for `terminal_tab_move` (task 1571): within its
        // strip, or into the strip of another window. A move -- the panes
        // keep their windows and surfaces (`tabs::move_tab_for_tool`).
        ffi::ACTION_POLTER_TAB_MOVE => layout::perform_tab_move(&action, target_surface(&target)),
        ffi::ACTION_POLTERGEIST_MOVE_PANE => layout::perform_move_pane(&action, target_surface(&target)),

        // A terminal lit up for the person to find (`terminal_highlight`,
        // task 1690): answered before this returns, as a tab move is.
        ffi::ACTION_POLTER_HIGHLIGHT => layout::perform_highlight(&action, target_surface(&target)),

        // Stacking terminals in one pane (`Binding.zig`, `pane_stack`; task
        // 1583). **Answered now**: a verb with nothing to do returns false
        // so the key falls through, as macOS's does; one that has is queued
        // for the window's thread, on the pane the action named.
        // Task 1797: the core stacks a worker in front in the place of the
        // pane it names. Answered now, as `new_split` is: "will" only when
        // the op would be taken, and the cell left alone otherwise -- the
        // core then splits instead and says so.
        ffi::ACTION_POLTERGEIST_NEW_STACKED => {
            let (cwd, result) = action.as_poltergeist_new_stacked();
            let at = target_surface(&target).and_then(tabs::pane_id_of_surface);
            let offered = origin.is_some_and(|f| tabs::pane_stack_offers(f, polter_split_tree::stack::Verb::New, at));
            if !offered {
                alogf!(origin, "[action] poltergeist_new_stacked onto={:?}: that place takes no stack now; not taken", at);
                return false;
            }
            alogf!(origin, "[action] poltergeist_new_stacked onto={:?} cwd={}", at, cwd.as_deref().unwrap_or("(inherited)"));
            let queued = queue_from(origin, Op::WorkerStacked(cwd, at), "poltergeist_new_stacked action");
            if queued && !result.is_null() {
                // `ghostty_action_poltergeist_new_stacked_result_e`: 1 == WILL_STACK.
                unsafe { result.write(1) };
            }
            queued
        }
        ffi::ACTION_PANE_STACK => {
            let v = action.as_i32();
            let at = target_surface(&target).and_then(tabs::pane_id_of_surface);
            let Some(verb) = polter_split_tree::stack::Verb::from_c(v) else {
                alogf!(origin, "[action] pane_stack {}: a verb this host does not know; nothing done", v);
                return false;
            };
            let offered = origin.is_some_and(|f| tabs::pane_stack_offers(f, verb, at));
            if !offered {
                alogf!(origin, "[action] pane_stack {:?} from={:?}: nothing to do there; not taken", verb, at);
                return false;
            }
            alogf!(origin, "[action] pane_stack {:?} from={:?}", verb, at);
            queue_from(origin, Op::PaneStack(verb, at), "pane_stack action")
        }

        // owed: 286 -- reviewed and deferred; there is no transparency to toggle.
        ffi::ACTION_TOGGLE_BACKGROUND_OPACITY => {
            alogf!(
                origin,
                "[action] toggle_background_opacity: deferred (task 286) -- this host makes no \
                 transparent windows, so the toggle would have nothing to toggle. Reviewed and \
                 not done, rather than missed."
            );
            false
        }

        // **Looked at and deferred this round, with a reason -- not an
        // oversight.** The core offers a timer to hold the process open after
        // the last window goes. This host has nothing for that timer to hold
        // open, and the shape of the gap is checkable rather than a feeling:
        //
        //   * `winid::window_finished` decides the quit, in one place, from
        //     `left == 0` after `WM_DESTROY`. Four close routes were made to
        //     agree on that, and the agreement is the thing worth keeping.
        //   * That decision never reads `quit-after-last-window-closed`. On
        //     Windows the core's default for it is `false` (it is
        //     `builtin.os.tag == .linux`), so this host behaves as if it were
        //     `true` -- which is a separate owed item, and the one that has to
        //     land first.
        //   * A delay is only meaningful once a process with no windows is
        //     still something a person can reach. On this platform that means
        //     the always-resident tray icon, which does not exist yet.
        //
        // So a timer added today would be a second decider of `left == 0` with
        // nothing on the other side of the wait. The two things it waits for --
        // the config key being read, and a windowless process still being
        // reachable -- have to land in that order.
        //
        // The marker below is one line on purpose: the walk in
        // `src/apprt/action.zig` attributes it to the arm only while it is the
        // last comment line before it, and a wrapped marker reads as prose.
        // owed: 285 -- reviewed and deferred; needs the key read, then a tray.
        ffi::ACTION_QUIT_TIMER => {
            // process-wide: whether the process quits is a fact about the
            // process, not about any one window
            plogf!(
                "[action] quit_timer mode={}: deferred (task 285) -- the quit is decided in one \
                 place (`winid::window_finished`, on `left == 0`) and a timer would be a second \
                 decider of it. Reviewed and not done, rather than missed.",
                action.as_i32()
            );
            false
        }

        // **The one that was owed and now is not.** `Binding.zig` marks this
        // "Only implemented on Linux (GTK) ... Other platforms are as of now
        // untested", and untested is not not-applicable: Windows has an
        // on-screen keyboard, and a tablet with no physical keyboard is the
        // machine this row is for.
        //
        // **Per surface, because the log line is**: the keyboard belongs to no
        // window of ours, but which terminal asked is the one fact that pairs
        // this line with what somebody pressed. App-targeted is refused rather
        // than applied to whichever window is in front -- an action that names
        // no terminal has not said which one wanted a keyboard.
        //
        // `osk.rs`'s header says which of Windows' two on-screen keyboards
        // this starts, why the other one is not attempted, and which layers of
        // "it worked" a machine with no touch screen can and cannot show.
        ffi::ACTION_SHOW_ON_SCREEN_KEYBOARD => match origin {
            Some(frame) => osk::show(frame),
            None => {
                // process-wide: the action named no window, so there is no
                // terminal this could be about
                plogf!(
                    "[action] show_on_screen_keyboard names no window (target tag={}); \
                     not started",
                    target.tag
                );
                false
            }
        },
        ACTION_RENDER => true,

        // Fired once, synchronously, at surface creation (see
        // `Action.Key.history_filename`'s doc comment) -- the same timing
        // `ACTION_PWD` above documents for the first `pwd`, so the same
        // held-until-the-pane-exists handling applies; see
        // `tabs::set_history_filename_for_surface` and `Pane::history`.
        ACTION_HISTORY_FILENAME => {
            let Some(filename) = action.as_cstr().map(|c| c.to_string_lossy().to_string()) else {
                return true;
            };
            match target_surface(&target) {
                Some(s) => {
                    let attached = tabs::set_history_filename_for_surface(s, filename.clone());
                    // Same non-failure as `pwd`'s `attached=0` above: held
                    // pending until `create_pane` collects it.
                    alogf!(origin, "[action] history_filename {:?} surface={:?} attached={}", filename, s, attached as u8);
                }
                None => alogf!(origin, "[action] history_filename {:?} with no surface (tag={}); dropped", filename, target.tag),
            }
            true
        }

        // **An action this host does not answer leaves a line.**
        //
        // This arm was bare `_ => false`, and `new_window` fell through it
        // for the whole life of the port: the menu row was not greyed, so a
        // person could click `文件 ▸ 新建窗口`, and **nothing happened and
        // nothing was written anywhere**. The only reading of that defect was
        // the screen -- and "I clicked it and nothing happened" is the one
        // report that cannot be checked afterwards against a log.
        //
        // Rate-limited rather than unconditional: some of these arrive on
        // every frame from the core, and a line per frame is how a log stops
        // being read at all. First sighting of each tag, then every 500th.
        tag => {
            let n = UNHANDLED.fetch_add(1, Ordering::Relaxed) + 1;
            let first = UNHANDLED_SEEN
                .lock()
                .map(|mut v| {
                    let fresh = !v.contains(&tag);
                    if fresh {
                        v.push(tag);
                    }
                    fresh
                })
                .unwrap_or(false);
            if first || n % 500 == 0 {
                // process-wide: the core asked this host for something it does
                // not implement; no window is involved in the refusal
                plogf!(
                    "[action] tag={} is not implemented by this host; returning false \
                     (#{} unhandled so far{})",
                    tag,
                    n,
                    if first { ", first of this tag" } else { "" }
                );
            }
            false
        }
    }
}

/// How many actions this host has declined, and which tags have been seen.
///
/// **A tag is reported the first time and then counted**, because the two
/// questions a reader has are different: "is this action wired up?" is
/// answered once, and "is something hammering us with an action we ignore?"
/// is answered by a number.
static UNHANDLED: AtomicU32 = AtomicU32::new(0);
static UNHANDLED_SEEN: std::sync::Mutex<Vec<u32>> = std::sync::Mutex::new(Vec::new());

// ------------------------------------------------------------- window proc

/// This window's DPI, for the metrics that have a per-DPI form.
pub fn dpi_for(hwnd: HWND) -> u32 {
    let dpi = unsafe { GetDpiForWindow(hwnd) };
    if dpi == 0 {
        96
    } else {
        dpi
    }
}

/// The two halves of an `lParam` carrying a point. Signed, because a captured
/// pointer dragged off the left edge reports negative x, and reading it
/// unsigned makes the tab jump to the far right.
fn lo_i16(lp: LPARAM) -> i32 {
    (lp.0 & 0xFFFF) as u16 as i16 as i32
}
fn hi_i16(lp: LPARAM) -> i32 {
    ((lp.0 >> 16) & 0xFFFF) as u16 as i16 as i32
}

/// The frame. It owns the tab strip, the window-level state, and nothing
/// else: keys, text and the IME live on the surface windows (`tabs.rs`),
/// because those know which surface they belong to.
extern "system" fn wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    unsafe {
        match msg {
            // The watchdog's ping. Answering is one atomic store, so this arm
            // cannot itself be the thing that blocks -- and its arrival here
            // at all is the reading: it means this thread is still
            // dispatching, even if our own loop is not running.
            m if m == WM_ASK_CLOSE_PANE => {
                // On the window's own thread, and outside the op drain --
                // see `WM_ASK_CLOSE_PANE`.
                tabs::close_pane_asking(hwnd, wp.0 as u64);
                LRESULT(0)
            }
            m if m == WM_ASK_CLOSE_TAB => {
                // Same place, same reason: see `WM_ASK_CLOSE_TAB`.
                tabs::close_tab_mode_asking(hwnd, wp.0 as u32 as i32);
                LRESULT(0)
            }
            m if m == WM_ASK_QUIT => {
                // Same place, same reason: see `WM_ASK_QUIT`.
                tabs::quit_asking(hwnd);
                LRESULT(0)
            }

            m if m == WM_WD_PING => {
                WD_PONG.store(wp.0 as u64, Ordering::Relaxed);
                LRESULT(0)
            }
            // The colour rows of a pane's menu (task 1700): owner-drawn, so
            // their size and their drawing are asked of the menu's owner,
            // and which row is selected is said to it (taken note of, and
            // answered as before). Only while such a menu is up.
            WM_MEASUREITEM | WM_DRAWITEM | WM_MENUSELECT if crate::swatch_menu::on_owner_message(msg, wp, lp).is_some() => LRESULT(1),

            // The frame owns the strip only; it must still never let GDI
            // erase, or the strip flickers on every resize.
            WM_ERASEBKGND => LRESULT(1),

            // Accessibility. **Before anything that could answer it by
            // accident**: `WM_GETOBJECT` arrives with several different
            // object ids, and only one of them is the UI Automation tree --
            // `uia::on_get_object` answers `None` for the rest, including
            // MSAA's `OBJID_CLIENT`, and those go to `DefWindowProcW`
            // unchanged. Returning a provider for the wrong object id is how
            // a window comes to look like it has two conflicting trees.
            WM_GETOBJECT => match uia::on_get_object(hwnd, wp, lp) {
                Some(r) => r,
                None => DefWindowProcW(hwnd, msg, wp, lp),
            },

            m if m == WM_CONFIG_REDRAW => {
                // A layout, not only the layers over the panes: whether the
                // panes wear frames (`poltergeist-pane-frames`) is read there
                // and nowhere else, and a reload that turned them off left
                // the titles up until the next tab switch (#1579). It ends
                // in `panedrag::sync` and `divider::sync` itself.
                tabs::layout(hwnd);
                crate::divider::repaint(hwnd);
                LRESULT(0)
            }

            // --- the custom frame. See shell.rs for why each one is here. ---
            WM_NCCALCSIZE => match shell::nc_calc_size(hwnd, wp, lp) {
                Some(r) => r,
                None => DefWindowProcW(hwnd, msg, wp, lp),
            },
            WM_NCHITTEST => shell::hit_test(hwnd, lo_i16(lp), hi_i16(lp)),
            WM_NCMOUSEMOVE => {
                shell::nc_hover(hwnd, wp.0 as isize);
                DefWindowProcW(hwnd, msg, wp, lp)
            }
            WM_NCMOUSELEAVE => {
                shell::nc_hover(hwnd, 0);
                DefWindowProcW(hwnd, msg, wp, lp)
            }
            WM_NCLBUTTONDOWN => {
                if shell::nc_click(hwnd, wp.0 as isize) {
                    LRESULT(0)
                } else {
                    DefWindowProcW(hwnd, msg, wp, lp)
                }
            }
            // The caption's colours differ when the window is not the active
            // one, and nothing else would ask us to repaint for that.
            WM_ACTIVATE => {
                // A lit caption button is the pointer's business; coming to
                // or leaving the front, it is asked again (#1552).
                shell::forget_hover(hwnd);
                // Back at a window: a fallback balloon still in the corner
                // is taken down (#1579 T5).
                if (wp.0 & 0xFFFF) as u32 != WA_INACTIVE {
                    crate::notify::on_window_activated();
                }
                // Which window is in front decides whether the control room
                // is in the person's sight (task 1505).
                crate::control_room::presence_may_have_changed();
                // One of the three messages that change where the window is
                // -- the same three `LastWindowPosition` saves on. **Marked,
                // not written**: a drag delivers `WM_MOVE` continuously, and
                // the main loop is what touches the disk.
                // **Only the first frame's geometry is remembered.** The session file
                // holds one rectangle, so a second window dragged somewhere would
                // overwrite where the first one sits -- and the symptom is a window
                // that comes back in the wrong place next launch, blamed on nothing.
                // Giving each window its own remembered geometry is a bigger change
                // than B1-e; refusing to write the wrong one is not.
                if is_primary_frame(hwnd) {
                    session::mark_dirty();
                }
                // **Which terminal window the person is on, recorded here and
                // nowhere else.** The low word distinguishes activation from
                // deactivation; only activation is a new answer, and a
                // deactivation is not "no window" -- clicking a panel
                // deactivates the frame the panel belongs to.
                //
                // This runs in the frame window procedure, and the class it
                // serves (`PolterHost`) belongs to `create_frame` alone -- so
                // a panel taking the focus cannot reach this line. That is why
                // `tabs::overlay_frame` can be a record rather than a query.
                if (wp.0 & 0xFFFF) as u32 != WA_INACTIVE {
                    tabs::note_activated(hwnd);
                }
                let _ = InvalidateRect(Some(hwnd), None, false);
                DefWindowProcW(hwnd, msg, wp, lp)
            }

            WM_PAINT => {
                strip::paint(hwnd);
                LRESULT(0)
            }

            // The strip owns the pointer while it is over it; below it, a
            // pane's title is where the pane is picked up (task 1549).
            WM_LBUTTONDOWN => {
                if !panedrag::title_press(hwnd, lo_i16(lp), hi_i16(lp)) {
                    strip::on_button_down(hwnd, lo_i16(lp), hi_i16(lp));
                }
                LRESULT(0)
            }
            WM_MOUSEMOVE => {
                if !panedrag::on_move() {
                    strip::on_mouse_move(hwnd, lo_i16(lp), hi_i16(lp));
                }
                LRESULT(0)
            }
            WM_LBUTTONUP => {
                if !panedrag::on_up() {
                    strip::on_button_up(hwnd, lo_i16(lp), hi_i16(lp));
                }
                LRESULT(0)
            }
            // A drag the frame was holding the pointer for -- a pane's or a
            // tab's -- that loses the capture without the button coming up
            // (Alt+Tab, a dialog) is put back, not left half done.
            WM_CAPTURECHANGED => {
                if HWND(lp.0 as *mut c_void) != hwnd {
                    panedrag::capture_lost();
                    strip::capture_lost(hwnd);
                }
                LRESULT(0)
            }
            WM_SETCURSOR => {
                if (lp.0 & 0xFFFF) as u32 == HTCLIENT && panedrag::title_cursor(hwnd) {
                    LRESULT(1)
                } else {
                    DefWindowProcW(hwnd, msg, wp, lp)
                }
            }
            WM_LBUTTONDBLCLK => {
                strip::on_double_click(hwnd, lo_i16(lp), hi_i16(lp));
                LRESULT(0)
            }
            WM_MOUSELEAVE => {
                strip::on_mouse_leave(hwnd);
                LRESULT(0)
            }
            WM_MOUSEWHEEL => {
                strip::on_wheel(hwnd, ((wp.0 >> 16) & 0xFFFF) as i16);
                LRESULT(0)
            }

            // The right button over the strip. **Two messages, because the
            // strip is two things**: the tabs answer `HTCLIENT` (see
            // `shell::hit_test`) and so send client mouse messages, while the
            // empty space answers `HTCAPTION` so the window can be dragged by
            // it -- and a caption never sends `WM_RBUTTONUP` at all. Handling
            // only the first would leave `s4.md` §3.3's third menu
            // unreachable, and the symptom would be a menu that "sometimes"
            // does not appear.
            //
            // On the up, not the down: pressing and sliding off has to be a
            // way out of a menu, the same as it is for the close cross.
            WM_RBUTTONUP => {
                strip::on_right_click(hwnd, lo_i16(lp), hi_i16(lp));
                LRESULT(0)
            }
            WM_NCRBUTTONUP => {
                if strip::on_nc_right_click(hwnd, lo_i16(lp), hi_i16(lp)) {
                    LRESULT(0)
                } else {
                    // Not ours: the window's own system menu, which is still
                    // the right answer for the rest of the caption.
                    DefWindowProcW(hwnd, msg, wp, lp)
                }
            }

            // The frame resizes; the active child follows and tells the core.
            WM_SIZE => {
                // **Only the first frame's geometry is remembered.** The session file
                // holds one rectangle, so a second window dragged somewhere would
                // overwrite where the first one sits -- and the symptom is a window
                // that comes back in the wrong place next launch, blamed on nothing.
                // Giving each window its own remembered geometry is a bigger change
                // than B1-e; refusing to write the wrong one is not.
                if is_primary_frame(hwnd) {
                    session::mark_dirty();
                }
                // A project records where each of its windows is; a drag is
                // many of these and one write (`project_session::note`).
                project_session::note(polter_projects::autosave::Change::WindowFrame);
                tabs::layout(hwnd);
                // The dividers are synced by `layout` itself, from inside it.
                // The grid sign is measured after, so it reads the client rect
                // the child actually ended up with rather than the one it had
                // a moment ago.
                hud::on_frame_resized();
                LRESULT(0)
            }

            // The composition is somewhere else on screen now even though its
            // text did not change. TSF does not come back to ask on its own.
            WM_MOVE => {
                // **Only the first frame's geometry is remembered.** The session file
                // holds one rectangle, so a second window dragged somewhere would
                // overwrite where the first one sits -- and the symptom is a window
                // that comes back in the wrong place next launch, blamed on nothing.
                // Giving each window its own remembered geometry is a bigger change
                // than B1-e; refusing to write the wrong one is not.
                if is_primary_frame(hwnd) {
                    session::mark_dirty();
                }
                project_session::note(polter_projects::autosave::Change::WindowFrame);
                ime_layout_changed();
                // The layers over the panes are windows of their own and do
                // not move with the frame.
                panedrag::sync(hwnd);
                LRESULT(0)
            }

            // The core's cell-derived floor, expressed to Windows.
            WM_GETMINMAXINFO => {
                tabs::apply_min_max(hwnd, lp.0 as *mut MINMAXINFO);
                LRESULT(0)
            }

            // Queued tab/window mutations run here, on the thread that owns
            // the windows. See tabs.rs.
            tabs::WM_POLTER_OP => {
                let app = APP.load(Ordering::Acquire);
                let hinst: HINSTANCE = GetModuleHandleW(None).unwrap().into();
                tabs::run_ops(hwnd, app, hinst);
                LRESULT(0)
            }

            // Queued inspector open/show/hide requests. Same reason as
            // `tabs::WM_POLTER_OP` just above: `cb_action` may be on the
            // core's thread, and creating or destroying a window off the
            // thread that owns it is undefined.
            inspector::WM_POLTER_INSPECTOR_OP => {
                let hinst: HINSTANCE = GetModuleHandleW(None).unwrap().into();
                inspector::run_ops(hinst);
                LRESULT(0)
            }

            // The core said the control room's snapshot changed. Fetched
            // here, on the thread the export has to be called on.
            control_room_source::WM_POLTER_CONTROL_ROOM => {
                control_room_source::on_message();
                LRESULT(0)
            }

            // The frame never types. Hand the keyboard to the tab.
            WM_SETFOCUS => {
                tabs::focus_active(hwnd);
                LRESULT(0)
            }

            // High contrast on or off arrives as these; the window's chrome
            // follows its terminal otherwise, which no system setting
            // changes (task 1550). The message still goes on to the default.
            WM_THEMECHANGED | WM_SYSCOLORCHANGE => {
                crate::shell::recolor_now(hwnd);
                DefWindowProcW(hwnd, msg, wp, lp)
            }
            WM_SETTINGCHANGE if crate::theme::is_colour_change(lp) => {
                // Every frame gets this message and each one tells the core;
                // the core ignores a scheme it already has, so the second
                // window's call changes nothing (`App.colorSchemeEvent`).
                crate::theme::tell_core_color_scheme("ImmersiveColorSet");
                crate::shell::recolor_now(hwnd);
                DefWindowProcW(hwnd, msg, wp, lp)
            }

            WM_DPICHANGED => {
                let dpi = (wp.0 & 0xFFFF) as f64;
                let scale = dpi / 96.0;
                // **Only the window the message arrived at.** This is the
                // one place a second monitor's DPI enters the host, and with
                // one `scale` for the process, dragging window 2 onto a
                // different display rescaled window 1's strip and panes too.
                if let Some(mut w) = tabs::window(hwnd) {
                    w.scale = scale;
                }
                let s = tabs::active_surface(hwnd);
                if !s.is_null() {
                    (api().surface_set_content_scale)(s, scale, scale);
                }
                // The control room's chats in this window too (task 2015).
                chat_native::rescale(hwnd, scale);
                tabs::layout(hwnd);
                wlogf!(hwnd, "[win] dpi changed -> scale {}", scale);
                LRESULT(0)
            }

            // The global hotkey. It arrives here even when Polter is not the
            // foreground application -- that is the entire point of it, and
            // the reason it is a `RegisterHotKey` and not an accelerator.
            WM_HOTKEY => {
                // process-wide: the hotkey is registered once for the process
                // and fires whatever is in front -- the window it happens to
                // be delivered to is an accident of registration, not a fact
                // about which terminal the person meant
                plogf!("[quick] hotkey pressed (foreground={:?})", GetForegroundWindow().0);
                let app = APP.load(Ordering::Acquire);
                let hinst: HINSTANCE = GetModuleHandleW(None).unwrap().into();
                quick::toggle(app, hinst);
                LRESULT(0)
            }

            // **Asked to close, before anything has been destroyed.** The X,
            // the taskbar, the system menu, another program, and an Alt+F4
            // that no terminal consumed all arrive here, and `WM_CLOSE` does
            // not say which -- so neither does the log (#59). With a terminal
            // focused, Alt+F4 is the core's `close_window` binding instead.
            // The session is ending -- log-off or shutdown -- and nothing
            // after this is promised to run: every open project is written
            // now. `wp` is whether it really is ending.
            WM_ENDSESSION => {
                if wp.0 != 0 {
                    project_session::save_all();
                    core_quitting("the session is ending");
                }
                DefWindowProcW(hwnd, msg, wp, lp)
            }

            WM_CLOSE => {
                winid::close_requested(hwnd, winid::CloseVia::WmClose);
                // **Before anything is asked or closed**: the open projects
                // as they stand, all their pages still open and the right
                // one in front. The tabs that then close each make their own
                // save, which keeps this front (`project_session::tab_closing`).
                project_session::save_all();
                // **The tabs go before the window does.** Windows destroys a
                // frame's children with it, but it knows nothing about the
                // surfaces bound to them -- so without this the shells in a
                // closed window keep running with no window attached. It was
                // invisible while closing a window meant leaving the process.
                //
                // ⚠️ **One question for the whole window**, however many tabs
                // and panes it holds -- and if the answer is no, the window
                // stays: returning without `DefWindowProcW` is what keeps it,
                // because that is the call that destroys it.
                if !tabs::close_all_tabs_of_asking(hwnd) {
                    return LRESULT(0);
                }
                DefWindowProcW(hwnd, msg, wp, lp)
            }

            WM_DESTROY => {
                // The count, and whether that count means the process is
                // finished, on one line. **The two can disagree now**: a
                // second terminal window, or the settings window, keeps the
                // process up -- and `window_finished` says which of them it
                // was.
                // Same point as the other three. Windows has already torn the
                // window down by the time this arrives, so the record is made
                // here rather than earlier -- and `destroyed` is idempotent,
                // so a route that recorded it on the way in is not counted
                // twice.
                winid::window_finished(hwnd);
                // **After `window_finished`, not before.** That call takes
                // the count this window is still in, decides whether the
                // process is finished, and logs it; dropping the state first
                // would be one route answering "how many windows are left"
                // with a number that has already had this one taken off it.
                tabs::remove_window(hwnd);
                // The strip's own per-window state goes the same way, and for
                // a reason the tab state does not have: Windows recycles
                // `HWND`s, so an entry left under a dead handle can be found
                // again by the next window that gets it.
                strip::forget(hwnd);
                panedrag::forget(hwnd);
                // **Last, because it is the only moment both registries have
                // finished with this window.** Anywhere earlier it would be
                // reading one of the two legitimate disagreements. See
                // `winid::empty_agrees` for why it checks zero and nothing
                // else.
                winid::empty_agrees(hwnd);
                LRESULT(0)
            }

            _ => DefWindowProcW(hwnd, msg, wp, lp),
        }
    }
}

/// Drive a binding by name on the active surface. Returns what the core
/// said: false means it could not parse or could not perform it, and that
/// distinction is worth logging rather than swallowing.
/// Tell the core where the bundled resources are, and say so out loud.
///
/// # Why this has to exist at all
///
/// Four features are read out of one directory -- Poltergeist **plugins**
/// (`App.zig`'s `{resources}/polter/plugins`), **skills**, **themes**, and
/// **shell integration** -- and on Windows the host found none of them.
/// `os/resourcesdir.zig` says it plainly: *an empty resources directory is
/// not an error*. So all four simply did nothing, with no line anywhere
/// saying why, and the eight `provision.ps1` files shipped with the plugins
/// had never once been executed.
///
/// # Two routes, each the other's floor
///
/// `resourcesDir()` finds the directory two ways:
///
///  - **the environment variable**, which is what this function sets; and
///  - **climbing from the executable**, looking for
///    `<dir>/share/terminfo/ghostty.terminfo` and then using
///    `<dir>/share/ghostty`.
///
/// Both are done deliberately. The climb survives somebody copying the build
/// somewhere by hand and never reading our documentation; the variable makes
/// "the host knows where its resources are" a readable line in the log rather
/// than an inference. If one is wrong the other still works, and the log says
/// which one was in play.
///
/// # The variable is not taken at face value by the core
///
/// `resourcesdir.zig` calls `looksLikeOurs()` on it, which tests for one
/// subdirectory: `poltergeist`. **Setting a path that does not pass that test
/// is exactly equivalent to setting nothing**, and the core reports neither.
/// That is why `has_poltergeist` is its own field below rather than folded
/// into a single "looks fine" -- it is the core's own probe, quoted, so a
/// reader can tell "the variable was ignored" from "the variable was used and
/// the directory was thin".
///
/// # And passing that probe does not mean the rest is there
///
/// One subdirectory decides whether the whole directory counts. The other
/// three are reported separately for the same reason: a bundle with
/// `poltergeist/` and nothing else passes the core's check and then fails to
/// produce a single plugin, theme or shell integration -- silently, four
/// times over.
fn announce_resources_dir() {
    // Already set by whoever launched us: leave it, and say we did. A test
    // harness pointing at a build tree is a legitimate reason to override,
    // and silently replacing it would make that impossible to notice.
    if let Ok(v) = std::env::var("POLTER_RESOURCES_DIR") {
        if !v.is_empty() {
            // process-wide: the resources directory is one per process; every window reads the same one
            plogf!("[res] POLTER_RESOURCES_DIR already set to {:?}; leaving it", v);
            report_resources_dir(std::path::Path::new(&v));
            return;
        }
    }

    // `<exe dir>/../share/ghostty`, which is the layout `zig build` produces
    // (`bin/` beside `share/`) and the one the core's own climb expects.
    let Ok(exe) = std::env::current_exe() else {
        // process-wide: the resources directory is one per process; every window reads the same one
        plogf!("[res] current_exe() failed; POLTER_RESOURCES_DIR not set, so plugins, skills, themes and shell integration will all be absent");
        return;
    };
    let Some(bin) = exe.parent() else {
        // process-wide: the resources directory is one per process; every window reads the same one
        plogf!("[res] the executable has no parent directory; POLTER_RESOURCES_DIR not set");
        return;
    };

    // Two candidates: a `share/` beside the executable (a flat deployment,
    // which is how a test build is handed out), and one a level up next to
    // `bin/` (the layout `zig build` produces and the core's own climb
    // expects).
    //
    // # The order is the specific one first, and that is a fix rather than a
    // preference
    //
    // It used to be the other way round, because that was the canonical
    // install layout and the flat one read as the special case. **Nothing had
    // decided what should happen when both exist**, and on the test machine
    // both did: a build unpacked into `D:\polter\polter-<commit>\` found
    // `D:\polter\share\ghostty`, left over from an older deployment, and
    // used it.
    //
    // **That failure is worse than the one this function already reports.**
    // A missing directory leaves a line saying so, and somebody can read it.
    // This one logged a directory, logged that all four of its parts were
    // present, and then ran another version's plugins and themes -- so the
    // report that comes back is "the theme is wrong" and "a plugin behaves
    // oddly", with nothing in it about resources at all.
    //
    // Checking the flat location first cannot cost the canonical layout
    // anything: an install with `bin/` beside `share/` has no `share/` next
    // to the executable, so it falls through. The reverse is not true, which
    // is the whole asymmetry -- **the more specific location is the one that
    // cannot be claimed by accident.**
    //
    // Deliberately overriding from outside is still possible and still comes
    // first: `POLTER_RESOURCES_DIR`, handled above.
    //
    // **`parent()` rather than joining `..`**, so the path that reaches the
    // log and the environment is already normalised. The old form printed
    // `…\polter-<commit>\..\share\ghostty`, which reads as "inside the
    // package" unless somebody notices the two dots.
    let up = bin.parent().map(|p| p.join("share").join("ghostty"));
    let candidates: Vec<(std::path::PathBuf, &str)> = match up {
        Some(u) => vec![
            (bin.join("share").join("ghostty"), "beside the executable"),
            (u, "one level above the executable, NOT part of this package"),
        ],
        None => vec![(bin.join("share").join("ghostty"), "beside the executable")],
    };
    for (cand, where_) in &candidates {
        if cand.join("poltergeist").is_dir() {
            let s = cand.to_string_lossy().into_owned();
            std::env::set_var("POLTER_RESOURCES_DIR", &s);
            // **Where it came from, in words, on the same line.** A reader
            // comparing two paths character by character is a reader who will
            // eventually not bother; a clause saying which of the two it is
            // does not need comparing.
            // process-wide: the resources directory is one per process; every window reads the same one
            plogf!("[res] POLTER_RESOURCES_DIR = {:?} ({})", s, where_);
            report_resources_dir(cand);
            return;
        }
    }

    // **Nothing was set, and this says what was looked at.** Setting a path
    // that fails the core's probe is the same as setting nothing, so guessing
    // would buy nothing and would cost the reader this list.
    // process-wide: the resources directory is one per process; every window reads the same one
    plogf!(
        "[res] no resources directory found next to the executable; POLTER_RESOURCES_DIR left unset. Looked at: {}",
        candidates
            .iter()
            .map(|(c, w)| format!("{:?} ({})", c.to_string_lossy(), w))
            .collect::<Vec<_>>()
            .join(", ")
    );
    // process-wide: the resources directory is one per process; every window reads the same one
    plogf!(
        "[res] consequence: plugins, skills, themes and shell integration are all unavailable, and none of them reports its own absence"
    );
}

/// One line naming what is actually in the directory.
///
/// **Each of the four is checked separately**, because each is a different
/// feature going quiet and the core reports none of them.
fn report_resources_dir(dir: &std::path::Path) {
    let has = |sub: &str| dir.join(sub).is_dir();
    // process-wide: the resources directory is one per process; every window reads the same one
    plogf!(
        "[res] exists={} has_poltergeist={} has_shell-integration={} has_polter/plugins={} has_themes={}",
        dir.is_dir(),
        // The core's own probe (`looksLikeOurs`). False here means the
        // variable above is ignored entirely and silently.
        has("poltergeist"),
        has("shell-integration"),
        dir.join("polter").join("plugins").is_dir(),
        has("themes"),
    );
}

/// The config handle, for the settings UI's diagnostics.
pub fn config_handle() -> ffi::Config {
    CONFIG.load(Ordering::Acquire)
}

/// The app handle, for anything that has to talk to the core about the whole
/// process rather than about one surface.
pub fn app_handle() -> ffi::App {
    APP.load(Ordering::Acquire)
}

/// Put a freshly read config in place and hand back the one it replaced.
///
/// **The swap and the free are two steps on purpose.** Whoever calls this
/// owns the old handle afterwards and is the one who knows whether anything
/// else is still reading it; doing both here would put that judgement in the
/// wrong file. See `reload::perform`, which is the only caller and does the
/// free on the thread that owns every reader.
pub fn adopt_config(fresh: ffi::Config) -> ffi::Config {
    CONFIG.swap(fresh, Ordering::AcqRel)
}

/// Drive a binding on **a named surface**, rather than on whichever one has
/// focus.
///
/// **`binding` below is the wrong function whenever the caller knows which
/// terminal it means** -- a menu opened on one pane, an action the core asked
/// for on a particular surface. Resolving to the focused surface there is the
/// defect that has now been found five separate times in this port, and it is
/// invisible: with one pane the two are the same, and with two panes the wrong
/// one changes.
pub fn binding_on(surface: ffi::Surface, name: &str) -> bool {
    if surface.is_null() {
        // process-wide: a null surface names no window; that is the report
        plogf!("[action] binding {:?} asked for on a null surface; nothing done", name);
        return false;
    }
    unsafe { (api().surface_binding_action)(surface, name.as_ptr(), name.len()) }
}

/// Drive a binding on **the first window's** focused surface.
///
/// The accelerators and the menu reach this without saying which window they
/// came from. That is a gap rather than a decision: threading the window
/// through the accelerator table is its own change. Written down here so the
/// next reader sees an assumption instead of an answer.
pub fn binding(name: &str) -> bool {
    let frame = tabs::overlay_frame();
    let s = tabs::active_surface(frame);
    if s.is_null() {
        return binding_without_a_terminal(frame, name);
    }
    unsafe { (api().surface_binding_action)(s, name.as_ptr(), name.len()) }
}

/// A binding asked for while the window in front has no terminal in front:
/// the control room's tab, or no tab at all.
///
/// **It used to be `return false`, without a word**, which is the right
/// answer for exactly one of three kinds of action
/// (`polter_control_room::reach` has the three and the tests):
///
///  * the host's own -- a tab, a window, the palette: done here;
///  * the application's: any terminal there is performs it, and which one
///    makes no difference;
///  * a terminal's: refused, and now it says so.
fn binding_without_a_terminal(frame: HWND, name: &str) -> bool {
    use polter_control_room::reach::{self, Needs};
    if frame.0.is_null() {
        // process-wide: there is no window, so no window can be meant
        plogf!("[action] binding {:?} asked for with no window; nothing done", name);
        return false;
    }
    match reach::needs(name) {
        Needs::Nothing(host) => {
            wlogf!(frame, "[action] binding {:?} with no terminal in front -> the host's own: {:?}", name, host);
            tabs::perform_hosted(frame, host, "a binding with no terminal in front");
            true
        }
        Needs::AnyTerminal => {
            let any = tabs::any_surface();
            if any.is_null() {
                wlogf!(frame, "[action] binding {:?} with no terminal in front: app-scoped, but the application has no terminal to perform it on; nothing done", name);
                return false;
            }
            let ok = unsafe { (api().surface_binding_action)(any, name.as_ptr(), name.len()) };
            wlogf!(frame, "[action] binding {:?} with no terminal in front: app-scoped, performed on another terminal -> {}", name, ok);
            ok
        }
        Needs::Terminal => {
            wlogf!(frame, "[action] binding {:?} refused: it acts on the terminal in front, and the tab in front has none", name);
            false
        }
    }
}

// ------------------------------------------------------------- gl probe

/// The pixel format set on a window's DC, or 0 if none has been set.
///
/// **Why this stands in for a log line inside libghostty.** `wgl.init` must
/// call `SetPixelFormat` on the DC of the HWND it was handed before it can
/// create a context, and a pixel format is a property of that window's DC --
/// so it is readable from here, on this thread, without the core telling us
/// anything. libghostty's own `std.log` does not reach the process stderr on
/// Windows (dev-docs/windows/status.md, section 5.2), so this is the cheapest
/// observation available about whether WGL ever bound to our window at all.
///
/// A format that stays 0 forever means the core never got as far as our HWND.
/// A non-zero one means it did, and the black screen is downstream of that.
fn pixel_format_of(hwnd: HWND) -> i32 {
    use windows::Win32::Graphics::Gdi::{GetDC, ReleaseDC};
    use windows::Win32::Graphics::OpenGL::GetPixelFormat;
    if hwnd.0.is_null() {
        return -1;
    }
    unsafe {
        let hdc = GetDC(Some(hwnd));
        if hdc.is_invalid() {
            return -1;
        }
        let pf = GetPixelFormat(hdc);
        // CS_OWNDC: this is the window's own DC, so releasing it is a no-op
        // and does not disturb the one wgl.zig is holding.
        ReleaseDC(Some(hwnd), hdc);
        pf
    }
}

/// A hint about whether anything has ever been presented into the window.
///
/// Reading a GL window's front buffer through GDI is not guaranteed to work,
/// so this is a hint and not a measurement: **a black answer proves nothing,
/// a non-black answer proves the driver put something there.** It is here
/// because the host has no way to count `SwapBuffers` -- that call lives in
/// `wgl.zig` on the renderer thread -- and "the renderer presented a frame"
/// is otherwise unobservable from this side.
/// The colour at one point of a window's client area.
///
/// **Superseded `center_pixel` as the resize criterion, and the reason is the
/// criterion, not the code.** When a window grows, Windows keeps the old bits
/// and only invalidates what is new -- so the centre shows the *previous*
/// frame whether or not the renderer ever drew at the new size. A criterion
/// read there is blind to exactly the failure it exists to catch: it says
/// "still not black" in both the working case and the broken one.
///
/// The centre is still logged, because "the whole thing went black" is a
/// different failure and that is where it shows.
fn pixel_at(hwnd: HWND, x: i32, y: i32) -> u32 {
    use windows::Win32::Graphics::Gdi::{GetDC, GetPixel, ReleaseDC};
    if hwnd.0.is_null() {
        return 0xFFFF_FFFF;
    }
    unsafe {
        let hdc = GetDC(Some(hwnd));
        if hdc.is_invalid() {
            return 0xFFFF_FFFF;
        }
        let p = GetPixel(hdc, x, y);
        ReleaseDC(Some(hwnd), hdc);
        p.0
    }
}

/// A point inside the new client area that was **outside the old one**.
///
/// Those pixels cannot have come from the previous frame under any
/// preservation scheme, so a colour read there is a statement about the new
/// size and nothing else.
///
/// A fixed corner would not do: the top-right is newly exposed only when the
/// *width* grew, and a resize that only grows the height would be checked at
/// a point the old canvas still covers -- the same blindness, moved.
/// `None` means nothing grew, and then there is no such point and the
/// criterion does not apply.
fn newly_exposed_point(old: (i32, i32), new: (i32, i32)) -> Option<(i32, i32)> {
    let (ow, oh) = old;
    let (nw, nh) = new;
    // A few pixels in from the edge: window borders and rounding can put the
    // very last column somewhere that is nobody's canvas.
    const INSET: i32 = 4;
    if nw > ow + INSET * 2 {
        Some((ow + (nw - ow) / 2, (nh / 2).max(INSET)))
    } else if nh > oh + INSET * 2 {
        Some(((nw / 2).max(INSET), oh + (nh - oh) / 2))
    } else {
        None
    }
}

#[cfg(test)]
mod resize_criterion_tests {
    use super::newly_exposed_point;

    /// The property, not the formula: whatever point comes back must be
    /// somewhere the old canvas could not have painted.
    fn assert_outside(old: (i32, i32), new: (i32, i32)) {
        let (x, y) = newly_exposed_point(old, new).expect("something grew, so a point exists");
        assert!(
            x >= old.0 || y >= old.1,
            "point ({x},{y}) is inside the old {}x{} -- the old canvas covers it",
            old.0,
            old.1
        );
        assert!(x < new.0 && y < new.1, "point ({x},{y}) is outside the new {new:?}");
    }

    #[test]
    fn a_wider_window_is_probed_in_the_new_column() {
        assert_outside((984, 631), (1224, 631));
    }

    /// The case a fixed top-right corner would get wrong: the width did not
    /// change, so every x is still covered by the old canvas and only a large
    /// y is new.
    #[test]
    fn a_taller_window_is_probed_in_the_new_row() {
        assert_outside((984, 631), (984, 820));
        let (_, y) = newly_exposed_point((984, 631), (984, 820)).unwrap();
        assert!(y >= 631, "a height-only growth must be probed below the old bottom");
    }

    #[test]
    fn growing_both_ways_still_lands_outside() {
        assert_outside((984, 631), (1224, 820));
    }

    #[test]
    fn nothing_grew_has_no_point() {
        assert_eq!(newly_exposed_point((984, 631), (984, 631)), None);
        assert_eq!(newly_exposed_point((984, 631), (800, 500)), None);
    }

    /// A growth of a pixel or two is inside the border inset, and a point
    /// there says more about window chrome than about the renderer.
    #[test]
    fn a_growth_smaller_than_the_inset_does_not_count() {
        assert_eq!(newly_exposed_point((984, 631), (988, 631)), None);
        assert_eq!(newly_exposed_point((984, 631), (984, 635)), None);
    }
}

fn center_pixel(hwnd: HWND) -> u32 {
    use windows::Win32::Graphics::Gdi::{GetDC, GetPixel, ReleaseDC};
    if hwnd.0.is_null() {
        return 0xFFFF_FFFF;
    }
    unsafe {
        let mut rc = RECT::default();
        if GetClientRect(hwnd, &mut rc).is_err() {
            return 0xFFFF_FFFF;
        }
        let hdc = GetDC(Some(hwnd));
        if hdc.is_invalid() {
            return 0xFFFF_FFFF;
        }
        let p = GetPixel(hdc, (rc.right - rc.left) / 2, (rc.bottom - rc.top) / 2);
        ReleaseDC(Some(hwnd), hdc);
        p.0
    }
}

/// One-time detail once a format shows up: enough to say whether it is the
/// hardware, double-buffered, OpenGL format the renderer asked for.
fn log_pixel_format(hwnd: HWND, pf: i32) {
    use windows::Win32::Graphics::Gdi::{GetDC, ReleaseDC};
    use windows::Win32::Graphics::OpenGL::{DescribePixelFormat, PIXELFORMATDESCRIPTOR};
    unsafe {
        let hdc = GetDC(Some(hwnd));
        if hdc.is_invalid() {
            return;
        }
        let mut pfd = PIXELFORMATDESCRIPTOR::default();
        let n = DescribePixelFormat(
            hdc,
            pf,
            std::mem::size_of::<PIXELFORMATDESCRIPTOR>() as u32,
            Some(&mut pfd),
        );
        ReleaseDC(Some(hwnd), hdc);
        if n == 0 {
            logf!("[gl] pixel format {} set, but DescribePixelFormat failed", pf);
            return;
        }
        // 0x04 PFD_DRAW_TO_WINDOW, 0x20 PFD_SUPPORT_OPENGL, 0x100 PFD_DOUBLEBUFFER
        //
        // **`alpha` is here for a question this line could not answer.**
        // `toggle_background_opacity` (task 286) needs a framebuffer with an
        // alpha channel before any of the window-composition work is worth
        // starting, and `alpha=0` would mean the pixel format has to change
        // first -- a renderer change rather than a window one. That is the
        // cheapest reading in the whole of 286 and it was missing from the
        // one line that already prints everything else about this format.
        //
        // ⚠️ It says what the format carries, **not** that anything is drawn
        // translucent: nothing in this host asks for transparency yet.
        logf!(
            "[gl] pixel format {} on {:?}: flags=0x{:x} (window={} opengl={} double={}) color={} alpha={} depth={}",
            pf,
            hwnd.0,
            pfd.dwFlags.0,
            pfd.dwFlags.0 & 0x04 != 0,
            pfd.dwFlags.0 & 0x20 != 0,
            pfd.dwFlags.0 & 0x100 != 0,
            pfd.cColorBits,
            pfd.cAlphaBits,
            pfd.cDepthBits
        );
    }
}

// -------------------------------------------------------------------- main

fn load_api() -> Option<Api> {
    unsafe {
        let internal = LoadLibraryA(s!("ghostty-internal.dll")).ok()?;
        logf!("LoadLibrary ghostty-internal.dll -> ok");
        let vt = LoadLibraryA(s!("ghostty-vt.dll")).ok()?;
        logf!("LoadLibrary ghostty-vt.dll -> ok");

        macro_rules! sym {
            ($lib:expr, $name:literal) => {{
                let p = GetProcAddress($lib, s!($name));
                if p.is_none() {
                    logf!("FATAL missing symbol {}", $name);
                    return None;
                }
                std::mem::transmute(p.unwrap())
            }};
        }
        Some(Api {
            init: sym!(internal, "ghostty_init"),
            config_loader: ConfigLoader::resolve(
                sym!(internal, "ghostty_config_new"),
                sym!(internal, "ghostty_config_load_default_files"),
                sym!(internal, "ghostty_config_load_cli_args"),
                sym!(internal, "ghostty_config_load_recursive_files"),
                sym!(internal, "ghostty_config_finalize"),
            ),
            info: sym!(internal, "ghostty_info"),
            config_open_path: sym!(internal, "ghostty_config_open_path"),
            string_free: sym!(internal, "ghostty_string_free"),
            config_diagnostics_count: sym!(internal, "ghostty_config_diagnostics_count"),
            config_get_diagnostic: sym!(internal, "ghostty_config_get_diagnostic"),
            config_keybind_count: sym!(internal, "ghostty_config_keybind_count"),
            config_keybind: sym!(internal, "ghostty_config_keybind"),
            config_action_title: sym!(internal, "ghostty_config_action_title"),
            config_get: sym!(internal, "ghostty_config_get"),
            app_update_config: sym!(internal, "ghostty_app_update_config"),
            surface_update_config: sym!(internal, "ghostty_surface_update_config"),
            app_set_color_scheme: sym!(internal, "ghostty_app_set_color_scheme"),
            surface_set_color_scheme: sym!(internal, "ghostty_surface_set_color_scheme"),
            config_free: sym!(internal, "ghostty_config_free"),
            app_new: sym!(internal, "ghostty_app_new"),
            app_tick: sym!(internal, "ghostty_app_tick"),
            app_quitting: sym!(internal, "ghostty_app_quitting"),
            surface_config_new: sym!(internal, "ghostty_surface_config_new"),
            surface_new: sym!(internal, "ghostty_surface_new"),
            app_last_error: sym!(internal, "ghostty_app_last_error"),
            surface_refresh: sym!(internal, "ghostty_surface_refresh"),
            surface_needs_confirm_quit: sym!(internal, "ghostty_surface_needs_confirm_quit"),
            surface_draw: sym!(internal, "ghostty_surface_draw"),
            surface_set_size: sym!(internal, "ghostty_surface_set_size"),
            surface_set_content_scale: sym!(internal, "ghostty_surface_set_content_scale"),
            surface_set_focus: sym!(internal, "ghostty_surface_set_focus"),
            surface_set_occlusion: sym!(internal, "ghostty_surface_set_occlusion"),
            surface_free: sym!(internal, "ghostty_surface_free"),
            surface_capture_scrollback: sym!(internal, "ghostty_surface_capture_scrollback"),
            surface_set_scrollback_journal: sym!(internal, "ghostty_surface_set_scrollback_journal"),
            surface_binding_action: sym!(internal, "ghostty_surface_binding_action"),
            app_personas: sym!(internal, "ghostty_app_personas"),
            surface_persona_face: sym!(internal, "ghostty_surface_persona_face"),
            app_persona_catalog: sym!(internal, "ghostty_app_persona_catalog"),
            app_persona_put: sym!(internal, "ghostty_app_persona_put"),
            app_persona_delete: sym!(internal, "ghostty_app_persona_delete"),
            app_persona_restore: sym!(internal, "ghostty_app_persona_restore"),
            app_persona_adopt: sym!(internal, "ghostty_app_persona_adopt"),
            app_persona_acknowledge: sym!(internal, "ghostty_app_persona_acknowledge"),
            app_official_skills: sym!(internal, "ghostty_app_official_skills"),
            app_official_skill_put: sym!(internal, "ghostty_app_official_skill_put"),
            app_official_skill_restore: sym!(internal, "ghostty_app_official_skill_restore"),
            app_official_skill_acknowledge: sym!(internal, "ghostty_app_official_skill_acknowledge"),
            app_agent_clis: sym!(internal, "ghostty_app_agent_clis"),
            surface_poltergeist_id: sym!(internal, "ghostty_surface_poltergeist_id"),
            app_control_snapshot: sym!(internal, "ghostty_app_control_snapshot"),
            app_control_act: sym!(internal, "ghostty_app_control_act"),
            // Optional (`Api::app_control_page`): asked for by name, and its
            // absence said once rather than ending the load.
            app_control_page: {
                let p = GetProcAddress(internal, s!("ghostty_app_control_page"));
                if p.is_none() {
                    logf!("optional symbol ghostty_app_control_page missing: the control room's pages will have no data");
                }
                p.map(|p| std::mem::transmute(p))
            },
            app_web_debugger_pending: GetProcAddress(internal, s!("ghostty_app_web_debugger_pending"))
                .map(|p| std::mem::transmute(p)),
            app_web_debugger_status: GetProcAddress(internal, s!("ghostty_app_web_debugger_status"))
                .map(|p| std::mem::transmute(p)),
            app_web_debugger_confirm: GetProcAddress(internal, s!("ghostty_app_web_debugger_confirm"))
                .map(|p| std::mem::transmute(p)),
            app_web_debugger_revoke: GetProcAddress(internal, s!("ghostty_app_web_debugger_revoke"))
                .map(|p| std::mem::transmute(p)),
            // Optional, like `app_control_page`: asked for by name, and a
            // core from before task 2628 simply has no preview.
            app_files: {
                let p = GetProcAddress(internal, s!("ghostty_app_files"));
                if p.is_none() {
                    logf!("optional symbol ghostty_app_files missing: the file preview will have no data");
                }
                p.map(|p| std::mem::transmute(p))
            },
            // Optional, and the only chat door this host has (task 2802,
            // W1): a core from before it answers Unsupported rather than
            // borrowing a socket or a terminal.
            app_chat_read: {
                let p = GetProcAddress(internal, s!("ghostty_app_chat_read"));
                if p.is_none() {
                    logf!("optional symbol ghostty_app_chat_read missing: the native chat has no data");
                }
                p.map(|p| std::mem::transmute(p))
            },
            app_control_presence: sym!(internal, "ghostty_app_control_presence"),
            app_notification_group: sym!(internal, "ghostty_app_notification_group"),
            app_key: sym!(internal, "ghostty_app_key"),
            surface_persona_launch: sym!(internal, "ghostty_surface_persona_launch"),
            app_plugin_list: sym!(internal, "ghostty_app_plugin_list"),
            app_plugin_test: sym!(internal, "ghostty_app_plugin_test"),
            app_plugin_configure: sym!(internal, "ghostty_app_plugin_configure"),
            app_config_form: sym!(internal, "ghostty_app_config_form"),
            app_storage_usage: sym!(internal, "ghostty_app_storage_usage"),
            app_storage_clear: sym!(internal, "ghostty_app_storage_clear"),
            app_config_set: sym!(internal, "ghostty_app_config_set"),
            app_config_set_result: sym!(internal, "ghostty_app_config_set_result"),
            app_config_form_search: sym!(internal, "ghostty_app_config_form_search"),
            app_poltergeist_screenshot_complete: sym!(internal, "ghostty_app_poltergeist_screenshot_complete"),
            clipboard_request_is_paste: sym!(internal, "ghostty_clipboard_request_is_paste"),
            surface_complete_clipboard_request: sym!(
                internal,
                "ghostty_surface_complete_clipboard_request"
            ),
            surface_deny_clipboard_request: sym!(
                internal,
                "ghostty_surface_deny_clipboard_request"
            ),
            surface_key: sym!(internal, "ghostty_surface_key"),
            surface_text: sym!(internal, "ghostty_surface_text"),
            surface_preedit: sym!(internal, "ghostty_surface_preedit"),
            surface_ime_point: sym!(internal, "ghostty_surface_ime_point"),
            surface_mouse_button: sym!(internal, "ghostty_surface_mouse_button"),
            surface_mouse_pos: sym!(internal, "ghostty_surface_mouse_pos"),
            surface_mouse_scroll: sym!(internal, "ghostty_surface_mouse_scroll"),
            surface_read_text: sym!(internal, "ghostty_surface_read_text"),
            surface_has_selection: sym!(internal, "ghostty_surface_has_selection"),
            surface_read_selection: sym!(internal, "ghostty_surface_read_selection"),
            surface_free_text: sym!(internal, "ghostty_surface_free_text"),
            cli_try_action: sym!(internal, "ghostty_cli_try_action"),
            translate: sym!(internal, "ghostty_translate"),
            translate_locale: sym!(internal, "ghostty_translate_locale"),
            codepoint_width: sym!(vt, "ghostty_unicode_codepoint_width"),
            grapheme_width: sym!(vt, "ghostty_unicode_grapheme_width"),
            surface_inspector: sym!(internal, "ghostty_surface_inspector"),
            inspector_free: sym!(internal, "ghostty_inspector_free"),
            inspector_set_focus: sym!(internal, "ghostty_inspector_set_focus"),
            inspector_set_content_scale: sym!(internal, "ghostty_inspector_set_content_scale"),
            inspector_set_size: sym!(internal, "ghostty_inspector_set_size"),
            inspector_mouse_button: sym!(internal, "ghostty_inspector_mouse_button"),
            inspector_mouse_pos: sym!(internal, "ghostty_inspector_mouse_pos"),
            inspector_mouse_scroll: sym!(internal, "ghostty_inspector_mouse_scroll"),
            inspector_key: sym!(internal, "ghostty_inspector_key"),
            inspector_text: sym!(internal, "ghostty_inspector_text"),
            inspector_opengl_init: sym!(internal, "ghostty_inspector_opengl_init"),
            inspector_opengl_render: sym!(internal, "ghostty_inspector_opengl_render"),
            inspector_opengl_shutdown: sym!(internal, "ghostty_inspector_opengl_shutdown"),
        })
    }
}

// ------------------------------------------------------- dying out loud

/// Where the log goes, resolved once while the process is healthy.
///
/// **Resolved at hook install, not at panic time.** `log_path` reads an
/// environment variable and asks for the executable's path; neither takes a
/// lock, but both allocate, and the panic path is the one place where doing
/// less is worth more than doing it lazily.
static PANIC_LOG: std::sync::OnceLock<std::path::PathBuf> = std::sync::OnceLock::new();

/// Set while the hook is running, so a panic *inside* the hook does not
/// recurse into it.
static IN_PANIC_HOOK: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// Write bytes to the real stderr handle, **taking no Rust lock**.
///
/// `eprintln!` goes through `std::io::Stderr`, which holds a lock. That lock
/// is re-entrant for the same thread and would almost certainly be fine --
/// and "almost certainly fine" is the wrong standard for the one code path
/// that only ever runs when something has already gone wrong.
fn raw_stderr(bytes: &[u8]) {
    use windows::Win32::System::Console::{GetStdHandle, STD_ERROR_HANDLE};
    unsafe {
        if let Ok(h) = GetStdHandle(STD_ERROR_HANDLE) {
            if !h.is_invalid() {
                let mut wrote = 0u32;
                let _ = windows::Win32::Storage::FileSystem::WriteFile(
                    h,
                    Some(bytes),
                    Some(&mut wrote),
                    None,
                );
            }
        }
    }
}

/// **Say so in the log file before dying.**
///
/// Without this, a panic in this program leaves *no evidence anywhere we
/// collect*. Three separate reasons, and each of them alone is enough:
///
///  - `[main] exiting` is printed **after** the message loop, so no abnormal
///    termination reaches it.
///  - The default hook writes to **stderr**, and `log_line` writes stdout and
///    the file. Nothing tees stderr into the file, and the file is the only
///    artifact anybody collects off the test machine.
///  - The process is launched detached, so its console -- this is a
///    `WINDOWS_CUI` binary, measured, not assumed -- is attached to nobody.
///
/// The result is that "no panic, no stderr, no exiting line" was recorded as
/// an unexplained death **twice**, when those three readings are true of
/// every panic this binary can have. They were never facts about the defect;
/// they were facts about where we were looking.
///
/// # What it takes no lock for, and why that is the whole design
///
/// **A panic hook runs before unwinding, so every lock the panicking thread
/// holds is still held.** A hook that needs one of them deadlocks -- a hung
/// process, which is harder to diagnose than the crash it replaced -- or
/// panics again, and `panic while panicking` aborts immediately with *less*
/// output than the default hook would have produced.
///
/// So this path touches nothing the rest of the program locks:
///
///  - the log path is already resolved (`PANIC_LOG`);
///  - the file is opened fresh here, so no shared handle and no `Mutex`;
///  - stderr is written through `WriteFile`, not `std::io::Stderr`;
///  - **it does not call `logf!`/`wlogf!`.** `wlogf!` would ask `winid` for a
///    window number, which takes `FRAMES` -- and a panic inside anything that
///    already holds `FRAMES` would then hang instead of reporting.
///
/// # What it does not catch, said out loud
///
/// Only Rust panics. An access violation, a stack overflow, an `abort()` from
/// the C side, an OOM kill: none of them come through here and none will
/// write a line. **That is not a shortcoming, it is the reading this buys.**
/// After this exists, a silent death with an empty log *rules panics out* --
/// which is a fact nobody could establish before.
fn install_panic_hook() {
    let _ = PANIC_LOG.set(log_path());
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        use std::sync::atomic::Ordering as O;
        // A panic inside this hook must not come back round. It gets one
        // fixed line through the lock-free path and nothing else.
        if IN_PANIC_HOOK.swap(true, O::SeqCst) {
            raw_stderr(b"[panic] panicked while reporting a panic; giving up\n");
            return;
        }

        let thread = std::thread::current();
        let name = thread.name().unwrap_or("<unnamed>").to_string();
        let where_ = match info.location() {
            Some(l) => format!("{}:{}:{}", l.file(), l.line(), l.column()),
            None => "<no location>".to_string(),
        };
        // `PanicHookInfo::payload_as_str` is not stable in this edition, so
        // the two shapes the standard library actually produces are read
        // directly. Anything else is reported as unrenderable rather than
        // silently becoming an empty message.
        let payload = info.payload();
        let msg = if let Some(s) = payload.downcast_ref::<&str>() {
            (*s).to_string()
        } else if let Some(s) = payload.downcast_ref::<String>() {
            s.clone()
        } else {
            "<panic payload is not a string>".to_string()
        };

        let line = format!(
            "[{}] [panic] thread {:?} panicked at {}: {}\n",
            now_str(),
            name,
            where_,
            msg
        );

        // The file first: it is the artifact that leaves the machine.
        // **The fourth writer, and it joins the other three.** This opened
        // the file itself, which is the shape task 317 was about: the open
        // fails whenever somebody else holds the file, and the `if let Ok`
        // says nothing when it does -- so the one record that exists to
        // explain a crash was the one most able to vanish.
        //
        // Going through the sink is also **safer here than the open was**,
        // which is the part worth stating because a panic path is where
        // "safer" has to be argued rather than assumed: after startup this is
        // an atomic load and a write, with **no allocation and no lock**,
        // while building a path and opening a file wants the heap -- and a
        // panic in an allocator is exactly when the heap is not to be asked.
        sink().write(line.as_bytes());
        raw_stderr(line.as_bytes());

        IN_PANIC_HOOK.store(false, O::SeqCst);
        // **The default hook still runs.** It prints the backtrace, which
        // this does not reproduce; taking that away to add a log line would
        // trade one kind of evidence for another.
        previous(info);
    }));
}

/// `--polter-host-panic-test[=MODE]`: panic on purpose, so the hook can be shown to work.
///
/// **A hook nobody has seen speak is indistinguishable from no hook**, and
/// the way that failure presents itself is the next silent death being
/// recorded as unexplained again -- except that this time everyone believes
/// the instrument is installed.
///
/// Three modes, because "the hook writes a line" is easy in the easy case and
/// silent deaths do not happen in the easy case:
///
///  - `--polter-host-panic-test` -- plain panic on the main thread.
///  - `--polter-host-panic-test=locked` -- panic **while holding the window-state lock**,
///    which is the case the design above exists for: a hook that reached for
///    that lock would hang here instead of reporting.
///  - `--polter-host-panic-test=thread` -- panic on a spawned thread. In a debug build
///    (`panic = "abort"` is set only on `[profile.release]`) this kills the
///    thread and **leaves the process running**, so the log line is the only
///    evidence the thread ever died.
///
/// It is an instrument, not a detour: nothing about the ordinary path changes
/// because this exists, and without the argument none of it runs.
fn maybe_panic_test() {
    if !host_flags().has("panic-test") {
        return;
    }
    let mode = host_flags().value("panic-test").unwrap_or("plain").to_string();
    logf!("--polter-host-panic-test={mode}: panicking on purpose to prove the hook speaks");
    match mode.as_str() {
        "locked" => {
            tabs::with_windows_mut(|_ws| {
                panic!("--polter-host-panic-test=locked: panicking with the window-state lock held");
            });
        }
        "thread" => {
            // unnamed-thread: it exists to panic and is joined on the next
            // line. Nothing can sample it -- by the time anybody has a reason
            // to look at this process, this thread has been gone for the
            // whole run.
            let h = std::thread::Builder::new()
                .name("polter-panic-test".into())
                .spawn(|| panic!("--polter-host-panic-test=thread: panicking off the main thread"))
                .expect("could not spawn the panic-test thread");
            // Joining an already-panicked thread returns `Err`; reported
            // rather than unwrapped, because unwrapping here would panic a
            // second time and confuse the reading this test exists to give.
            let joined_ok = h.join().is_ok();
            logf!(
                "--polter-host-panic-test=thread: the thread has ended (joined_ok={joined_ok}); \
                 the process is still running, which is the point"
            );
        }
        _ => panic!("--polter-host-panic-test: panicking on the main thread on purpose"),
    }
}

/// The name of the console-subsystem build that a `+action` runs as.
pub const CLI_EXE: &str = "polter-cli.exe";

/// `polter-cli.exe` beside `exe`, or `None` when it is not there.
///
/// # Which binary runs which action, and why it is not one rule
///
///   * **`+chat` -> `polter-cli.exe`.** It draws a full-screen TUI, which
///     needs real console handles; only the console-subsystem build attaches
///     to the tab's pseudoconsole and gets them.
///   * **`+mcp` -> `polter-host.exe`.** Unchanged, and deliberately: an agent
///     CLI starts it with **inherited pipes**, not a console, so it never
///     needed a console and the subsystem is irrelevant to it. It is also the
///     path an installed `settings.json` already names -- pointing it
///     somewhere else would break every machine that has one.
///   * **`+version`, `+list-actions`, and the rest -> whichever was run.**
///     They write to standard output and exit. Through a pipe (the usual
///     case) both builds behave identically; from a terminal by hand, only
///     the console build paints, which is the cost recorded at the top of
///     this file and the reason this binary exists.
///
/// **Existence is checked rather than assumed.** The two are shipped
/// together, so a missing one means an incomplete package -- and the caller
/// says so instead of starting something that cannot work.
fn cli_sibling(exe: &str) -> Option<String> {
    let path = std::path::Path::new(exe).with_file_name(CLI_EXE);
    if !path.is_file() {
        return None;
    }
    Some(path.to_string_lossy().into_owned())
}

/// This executable's own full path.
///
/// **The string the operating system gives back is used whole and is never
/// taken apart.** `GetModuleFileNameW` already answers the question "where am
/// I", correctly for a renamed executable and for one copied somewhere else,
/// because it reports the module that is actually loaded rather than anything
/// derived from `argv[0]` or from `PATH`. Every bug this function exists to
/// avoid comes from *doing something* to that answer -- joining it to a
/// directory, splitting it on a separator, re-resolving it -- and the
/// directory this repository lives in has a space in its name, so a split
/// would be wrong on the machine it is developed on.
///
/// The caller quotes it as one unit. That is not "handling spaces"; it is the
/// same rule -- the path stays one value from here to `CreateProcessW`.
fn own_exe_path() -> Option<String> {
    // 32K units: the documented ceiling for a path with the `\\?\` prefix.
    // Sized once rather than grown, because the retry loop is the part that
    // gets the truncation case wrong.
    let mut buf = vec![0u16; 32768];
    let n = unsafe { GetModuleFileNameW(None, &mut buf) } as usize;
    if n == 0 || n >= buf.len() {
        // process-wide: this is about the executable, not any window
        plogf!("[cli] GetModuleFileNameW failed or truncated (n={n})");
        return None;
    }
    Some(String::from_utf16_lossy(&buf[..n]))
}

/// Did the command line ask for a CLI action?
///
/// Answered here as well as by the core because two things depend on it
/// before the core is initialised, and one of them is not obvious: a CLI
/// action is a **terminal program**, and this host otherwise turns on
/// `GHOSTTY_LOG=stderr`. Logging to stderr underneath a full-screen TUI
/// scribbles over it. The other is that there is no reason to open a window.
///
/// ⚠️ **It is not "does an argument begin with `+`", and reading it that way
/// is the defect this delegation fixed.** `--help`, `-h` and `--version` name
/// actions to the core without a `+`, and `-e` stops the search; a run that
/// asked one of the first three fell through into loading libghostty, opening
/// a frame, opening a tab and starting a shell. The rule now lives in
/// `polter-cliargs`, beside the tests for it -- `polter-host` cannot be built
/// for this machine, so a rule kept in this file is a rule nothing here can
/// run.
fn cli_action_requested() -> bool {
    cli_action_in(std::env::args())
}

/// The same question, asked of an argument list rather than of this process.
///
/// Split out so `owns_the_log`'s rule has a floor: the real one reads `argv`
/// and is answered once per process, which leaves nothing a test can vary.
fn cli_action_in(args: impl Iterator<Item = String>) -> bool {
    polter_cliargs::asks_for_a_cli_action(args)
}

/// Where the log goes, given the two facts that decide it.
///
/// **The whole of the `owns_the_log` rule is this function**, so that the rule
/// can be asserted without a process whose `argv` cannot be changed.
fn log_path_given(owns: bool, pinned: Option<String>) -> std::path::PathBuf {
    if owns {
        if let Some(p) = pinned {
            return std::path::PathBuf::from(p);
        }
    }
    log_dir().join(log_file_name())
}

/// This process's log file name: `<exe stem>-<pid>.log`, or the day's shared
/// `<exe stem>-day-<yyyymmdd>.log` for a one-shot `+action` (task 1510).
///
/// # Why one-shot actions share a file
///
/// Claude Code runs `polter-cli.exe +hook` for every hook and `+statusline`
/// for every status line refresh. One file per process was **606 pairs in
/// twenty hours** in one package directory on the test machine (task 1509).
/// Which actions count as one-shot is `polter_hostlog::shares_a_daily_file`,
/// with the list read off the core's `Action` enum.
///
/// # Why that does not undo the reason for per-pid files
///
/// That reason is an old process's heartbeat read as a new one's. In the
/// shared file **every record carries its pid** (`log_line`), so whose line
/// it is stays a reading, not an inference. The GUI and the resident
/// actions (`+mcp`, `+chat`) keep a file of their own as before.
///
/// # Why concurrent appends from many processes are safe
///
/// `Sink` opens with `append(true)` and no `write(true)`, which Rust's
/// Windows `OpenOptions` turns into `FILE_APPEND_DATA` **without**
/// `FILE_WRITE_DATA`. For such a handle Windows places every `WriteFile` at
/// the end of the file as one operation, so two processes cannot write over
/// each other; and `log_line` hands each record, newline included, to one
/// write, so they cannot be spliced into each other either. The default share
/// mode lets every process open the file at once.
///
/// **Decided once**, so a one-shot action that runs across midnight does not
/// change files halfway, and so the log and its stdio verdict agree.
fn log_file_name() -> &'static str {
    static NAME: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    NAME.get_or_init(|| {
        if log_is_shared() {
            let t = unsafe { windows::Win32::System::SystemInformation::GetLocalTime() };
            polter_hostlog::day_log_name(&log_stem(), t.wYear, t.wMonth, t.wDay)
        } else {
            format!("{}-{}.log", log_stem(), std::process::id())
        }
    })
}

/// Whether this process writes the day's shared file rather than its own:
/// a one-shot `+action`. The GUI never does. See `log_file_name`.
fn log_is_shared() -> bool {
    static SHARED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *SHARED.get_or_init(|| {
        polter_cliargs::cli_action_name(std::env::args())
            .is_some_and(|a| polter_hostlog::shares_a_daily_file(&a))
    })
}

/// The directory every per-pid log of this process goes into.
///
/// `<state root>\polter\logs` by the core's rule (`polter_hostlog::log_dir`):
/// beside `polter\plugins`, which `plugins::log_path` already uses. When
/// neither variable names a root, or the directory cannot be made, the
/// temporary directory's `polter\logs`, and failing that the temporary
/// directory itself.
///
/// ⚠️ **Never the executable's directory**, not even as the last fallback.
/// That is the place task 1510 took the logs out of; a fallback that put them
/// back would bring the defect back on exactly the machines least able to
/// report it.
///
/// Answered once: every writer of every per-pid file asks, and the answer
/// must not move between the log and its stdio sidecar.
///
/// **A test binary writes into a directory of its own** (task 1540): the
/// first run of the host's tests on the test machine left
/// `polter-host-<pid>.log` files in the person's real
/// `%LOCALAPPDATA%\polter\logs`, beside the logs of the Polter they were
/// using.
/// `POLTER_HOST_LOG` does not cover it -- a record written before a test sets
/// it, and the stdio sidecar, both resolve through here.
fn log_dir() -> &'static std::path::Path {
    static DIR: std::sync::OnceLock<std::path::PathBuf> = std::sync::OnceLock::new();
    DIR.get_or_init(|| {
        #[cfg(test)]
        let state = Some(test_log_dir());
        #[cfg(not(test))]
        let state = polter_hostlog::log_dir(
            std::env::var_os("XDG_STATE_HOME").as_deref(),
            std::env::var_os("LOCALAPPDATA").as_deref(),
        );
        let temp = std::env::temp_dir();
        for d in state.into_iter().chain([temp.join("polter").join("logs")]) {
            if std::fs::create_dir_all(&d).is_ok() {
                return d;
            }
        }
        temp
    })
}

/// Where a test binary's logs go instead: `%TEMP%\polter-host-tests\logs`.
#[cfg(test)]
fn test_log_dir() -> std::path::PathBuf {
    std::env::temp_dir().join("polter-host-tests").join("logs")
}

/// Whether process `pid` is still running, for the log sweep.
///
/// **Answers "running" whenever it cannot be sure.** A process another user
/// owns, or one that is elevated, refuses `OpenProcess` with access denied --
/// and it exists. Only `ERROR_INVALID_PARAMETER`, which is what a pid nobody
/// holds gets, counts as gone. Wrong in this direction keeps a file one more
/// sweep; wrong in the other deletes the log of a live process.
fn pid_is_live(pid: u32) -> bool {
    use windows::Win32::Foundation::{CloseHandle, ERROR_INVALID_PARAMETER, STILL_ACTIVE};
    use windows::Win32::System::Threading::{
        GetExitCodeProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
    };
    match unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) } {
        Ok(h) => {
            let mut code = 0u32;
            let got = unsafe { GetExitCodeProcess(h, &mut code) };
            let _ = unsafe { CloseHandle(h) };
            got.is_err() || code == STILL_ACTIVE.0 as u32
        }
        Err(e) => e.code() != ERROR_INVALID_PARAMETER.to_hresult(),
    }
}

/// Bound the log directory: once now, then once an hour, on a thread of its
/// own (task 1510).
///
/// **The GUI process only** -- `main` calls this behind `owns_the_log`.
/// `polter-cli` children start often and several at once; letting each sweep
/// would have them racing to delete each other's files for no gain, since the
/// GUI that started them sweeps anyway.
///
/// **Its own thread, not the watchdog's.** The watchdog's loop is the
/// liveness instrument, and a directory listing on a slow or stuck disk would
/// make it go quiet exactly as a deadlock does. Not the UI thread either, for
/// the same reason the other way round.
///
/// The rule itself is `polter_hostlog::plan`, tested on the Mac.
///
/// **The limits are the person's settings** (`poltergeist-log-keep-days`,
/// `poltergeist-log-max-mb`, task 1511), read on the UI thread when the
/// config is loaded and reloaded (`read_log_limits`). This thread starts
/// before the config exists, so it waits for them -- a first pass with the
/// defaults would delete what somebody had set to keep longer -- and when
/// they have still not been read it skips that hour rather than guess.
/// `poltergeist-log-keep-days` and `poltergeist-log-max-mb` as last read,
/// `u32::MAX` for `unlimited`; meaningless until `LOG_LIMITS_KNOWN`.
static LOG_KEEP_DAYS: AtomicU32 = AtomicU32::new(14);
static LOG_MAX_MB: AtomicU32 = AtomicU32::new(128);
static LOG_LIMITS_KNOWN: AtomicBool = AtomicBool::new(false);

/// Read the log retention settings out of the config now in force. On the
/// UI thread, at startup and after every reload, like the screenshot
/// settings beside it (`shot::config_changed`).
pub fn read_log_limits() {
    const KEYS: [&str; 2] = ["poltergeist-log-keep-days", "poltergeist-log-max-mb"];
    let cfg = config_handle();
    if cfg.is_null() {
        return;
    }
    let mut got = [0u32; 2];
    for (key, out) in KEYS.iter().zip(got.iter_mut()) {
        let ok = unsafe { (api().config_get)(cfg, out as *mut u32 as *mut c_void, key.as_ptr(), key.len()) };
        if !ok {
            // process-wide: one set of log limits per process
            plogf!("[logs] {key} could not be read; the sweep keeps its last limits");
            return;
        }
    }
    LOG_KEEP_DAYS.store(got[0], Ordering::Release);
    LOG_MAX_MB.store(got[1], Ordering::Release);
    LOG_LIMITS_KNOWN.store(true, Ordering::Release);
    // process-wide: as above
    plogf!("[logs] retention: {} days, {} MB (u32::MAX is unlimited)", got[0], got[1]);
}

fn start_log_sweep() {
    const EVERY: std::time::Duration = std::time::Duration::from_secs(60 * 60);
    const WAIT_FOR_CONFIG: std::time::Duration = std::time::Duration::from_secs(120);
    let spawned = std::thread::Builder::new().name("polter-log-sweep".into()).spawn(|| {
        crate::name_this_thread("polter-log-sweep");
        let stem = log_stem();
        let me = std::process::id();
        let started = std::time::Instant::now();
        while !LOG_LIMITS_KNOWN.load(Ordering::Acquire) && started.elapsed() < WAIT_FOR_CONFIG {
            std::thread::sleep(std::time::Duration::from_secs(1));
        }
        loop {
            if !LOG_LIMITS_KNOWN.load(Ordering::Acquire) {
                // process-wide: the log directory belongs to the process
                plogf!("[logs] sweep skipped: the retention settings have not been read");
                std::thread::sleep(EVERY);
                continue;
            }
            let limits = polter_hostlog::Limits::from_config(
                LOG_KEEP_DAYS.load(Ordering::Acquire),
                LOG_MAX_MB.load(Ordering::Acquire),
            );
            match polter_hostlog::sweep(log_dir(), std::time::SystemTime::now(), &stem, me, &pid_is_live, limits) {
                Ok(r) => {
                    // process-wide: the log directory belongs to the process
                    plogf!(
                        "[logs] sweep dir={} deleted={} kept={} kept_bytes={} failed={} \
                         (limits: {} days, {} bytes)",
                        log_dir().display(),
                        r.deleted.len(),
                        r.kept,
                        r.kept_bytes,
                        r.failed.len(),
                        limits.max_age.as_secs() / 86400,
                        limits.max_bytes
                    );
                    for (name, why) in &r.failed {
                        // process-wide: as above
                        plogf!("[logs] could not delete {name}: {why}");
                    }
                }
                // process-wide: as above
                Err(e) => plogf!("[logs] sweep of {} failed: {e}", log_dir().display()),
            }
            std::thread::sleep(EVERY);
        }
    });
    if let Err(e) = spawned {
        // process-wide: one sweep thread for the process
        plogf!("[logs] FAILED to start the log sweep: {e:?} -- the log directory is unbounded this run");
    }
}

/// The first half of this process's log file name: **its own executable**, not
/// a fixed string.
///
/// # What it was, and what that cost
///
/// It was the literal `polter-host`, so `polter-cli.exe` -- the binary a
/// `+chat` tab runs, the same source built for the console subsystem -- wrote
/// `polter-host-<pid>.log`. Two different programs, one naming scheme, and the
/// only thing telling them apart was a pid nobody had written down.
///
/// It also made a tool wrong in a way nobody would notice:
/// `windows/tools/uia-tree-dump.ps1` picks **the newest `polter-host-*.log`
/// in the log directory** (beside the exe until task 1510), and a chat
/// subprocess started after the window is exactly
/// that -- so the dump's log could be a subprocess's while reading as the
/// host's. Deriving the stem separates them at the source rather than asking
/// that tool to guess.
///
/// # What is deliberately unchanged
///
/// **The pid stays, and it is the part that carries an argument.**
/// `write_stdio_verdict` explains it: a fixed name could itself be a redirect
/// target, and **nobody can name a pid before the process exists**. That
/// reasoning is about the pid and is untouched here; only the half that says
/// *which program* is now derived rather than assumed.
///
/// # The fallback, and why it is this one
///
/// A process that cannot name its own executable has worse problems than its
/// log's name, but it still has to write somewhere. It falls back to
/// `polter-host`, which is the name every tool and every page of
/// `dev-docs/windows/status.md` already knows -- an unfamiliar name would be a
/// second puzzle stacked on the first.
fn log_stem() -> String {
    std::env::current_exe()
        .ok()
        .and_then(|p| p.file_stem().map(|s| s.to_string_lossy().into_owned()))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "polter-host".to_string())
}

#[cfg(test)]
mod log_ownership_tests {
    use super::*;

    /// **The floor for the split itself.** If this stopped agreeing with the
    /// real `argv` question, every assertion below would be about a rule the
    /// program does not use.
    #[test]
    fn the_argument_question_is_the_one_the_process_asks() {
        let mine: Vec<String> = std::env::args().collect();
        assert_eq!(
            cli_action_in(mine.into_iter()),
            cli_action_requested(),
            "`cli_action_in` and `cli_action_requested` disagree about this \
             very process, so the tests below are about a different rule"
        );
    }

    #[test]
    fn a_plus_argument_makes_this_a_guest_and_argv_zero_is_not_one() {
        let a = |v: &[&str]| cli_action_in(v.iter().map(|s| s.to_string()));
        assert!(a(&["polter-host.exe", "+mcp"]));
        assert!(a(&["polter-host.exe", "--x", "+chat"]));
        assert!(!a(&["polter-host.exe"]));
        assert!(!a(&["polter-host.exe", "--polter-host-draw-on-paint"]));
        // The program's own path is skipped: a directory called `+tools` on
        // somebody's disk must not turn every run into a CLI action.
        assert!(!a(&["C:\\+tools\\polter-host.exe"]));
    }

    /// **The defect, stated as an assertion.** A guest that honours the pin
    /// is a guest that deletes the owner's log, because `main` clears
    /// `log_path()` on the way in.
    #[test]
    fn a_guest_never_resolves_to_the_pinned_path() {
        let pinned = "C:\\app\\the-gui-instance.log";
        assert_eq!(
            log_path_given(true, Some(pinned.to_string())),
            std::path::PathBuf::from(pinned),
            "the owner must still honour POLTER_HOST_LOG -- the tests that \
             redirect the log depend on it"
        );
        let guest = log_path_given(false, Some(pinned.to_string()));
        assert_ne!(
            guest,
            std::path::PathBuf::from(pinned),
            "a +action resolved to the pinned path; `main` would then delete it"
        );
        assert!(
            guest.to_string_lossy().contains(&std::process::id().to_string()),
            "a guest must fall back to the per-pid name, not to some third \
             thing: {}",
            guest.display()
        );
    }

    /// Task 1540: the host's tests wrote their logs into the person's own
    /// `%LOCALAPPDATA%\polter\logs`. `%TEMP%` is itself under
    /// `%LOCALAPPDATA%` on Windows, so the line held is "not under its
    /// `polter`", not "not under it at all".
    #[test]
    fn a_test_binary_never_logs_into_the_persons_own_log_directory() {
        let unpinned = log_path_given(true, None);
        if let Some(local) = std::env::var_os("LOCALAPPDATA").filter(|v| !v.is_empty()) {
            let theirs = std::path::Path::new(&local).join("polter");
            assert!(
                !unpinned.starts_with(&theirs),
                "a test's log resolved into the person's own {}: {}",
                theirs.display(),
                unpinned.display()
            );
        }
        // The floor: without it, a machine with no LOCALAPPDATA would pass
        // the line above by having nothing to compare against.
        assert!(
            unpinned.starts_with(test_log_dir()) || unpinned.starts_with(std::env::temp_dir()),
            "a test's log went somewhere other than the temporary directory: {}",
            unpinned.display()
        );
    }
}

/// Say whether the tester's notes are beside this program.
///
/// # Why this is a reading and not a pointer
///
/// The obvious line is "see TESTING.md next to this program". **That sentence
/// is false whenever the file was not copied**, which is the case it exists
/// to help with -- and a false line is worse than none, because someone who
/// looks and finds nothing concludes the log is stale rather than that the
/// packaging missed a file.
///
/// So this looks, and says which. **Present**: go and read it. **Absent**:
/// there is such a document and this copy did not come with one, so ask for
/// it. Nothing here can make the file arrive; what it can do is make its
/// absence visible instead of silent, which is the same bargain the build
/// identity line above strikes with a mismatched pair.
///
/// A missing file is not an error and nothing is refused because of it.
fn log_testing_notes() {
    let beside = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|d| d.join("TESTING.md")));
    match beside {
        // process-wide: a file beside the executable; no window is involved
        Some(p) if p.is_file() => plogf!("[build] tester's notes: {}", p.display()),
        // process-wide: as above -- the absence of a file beside the
        // executable belongs to the process, not to any window
        Some(p) => plogf!(
            "[build] tester's notes: NOT here ({} does not exist). \
             There is such a document; this copy did not come with one, so ask \
             whoever built it for TESTING.md.",
            p.display()
        ),
        // process-wide: as above
        None => plogf!(
            "[build] tester's notes: cannot tell -- this program cannot find its own \
             directory, so it cannot say whether TESTING.md is beside it."
        ),
    }
}

/// Give this process a stdout and a stderr **when Windows gave it none**.
///
/// # What this is for
///
/// A GUI subsystem process started from Explorer has no console, so
/// `GetStdHandle` answers with nothing for both streams. Two things write
/// there and have nowhere else to go: libghostty's log (`GHOSTTY_LOG=stderr`
/// is the only sink the core has on Windows) and the default panic hook's
/// backtrace. Pointing the missing handles at the log file keeps both, so
/// "the window is gone" cannot quietly also mean "the log is gone".
///
/// # Only the ones nobody gave us, and that rule is the whole design
///
/// A handle we already have came from whoever started us, and it is theirs,
/// not ours to redirect: a tester running `polter-host.exe > out.log 2>&1`
/// asked for that file, and an agent CLI that started `polter-host.exe +mcp`
/// handed us a **pipe it is speaking a protocol over**. Redirecting either
/// would be this change taking away output while claiming to take away a
/// window. So each stream is examined on its own and an existing one is left
/// exactly alone.
///
/// # Ordering
///
/// After `write_log_bom`, which is a `File::create` and therefore truncates:
/// a handle opened before it would be pointing into a file that then went
/// back to length zero. Before `install_panic_hook`, so that the default
/// hook's backtrace -- which this program does not reproduce itself -- has
/// somewhere to land from the first moment it could be needed.
///
/// The file handle is opened `FILE_APPEND_DATA` and deliberately never
/// closed. Append access is what makes the interleaving safe: every write
/// goes to the end of the file as one operation, so the core writing through
/// this handle and `log_line` opening the same path per line cannot land on
/// top of each other.
///
/// Returns the line to log about what it did. **It is returned rather than
/// logged here because the log banner has not been written yet**, and a line
/// above the banner is a line a reader cannot attribute to this run.
/// Which file on disk a handle refers to, or `None` for anything that is not
/// one.
///
/// **The `None` is the guard, not a shortfall.** `GetFileInformationByHandle`
/// fails for a pipe and for a console, which is exactly the set this must
/// never touch: the `+mcp` pipe an agent CLI speaks JSON-RPC over is a handle
/// that cannot answer this question, so it can never be mistaken for the log.
/// Two files are the same file when the volume and the file index agree --
/// path comparison would not do, because the same file reaches us as
/// `out.log`, `.\out.log` and a short 8.3 name, and would read as three.
fn file_identity(h: windows::Win32::Foundation::HANDLE) -> Option<(u32, u64)> {
    use windows::Win32::Storage::FileSystem::{
        GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION,
    };
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    unsafe { GetFileInformationByHandle(h, &mut info).ok()? };
    Some((
        info.dwVolumeSerialNumber,
        ((info.nFileIndexHigh as u64) << 32) | info.nFileIndexLow as u64,
    ))
}

/// Write the stdio verdict where the defect it is about cannot reach it.
///
/// # The diagnosis was written in the place it destroys
///
/// `adopt_std_handles` decides whether a standard handle it was given is the
/// very file this host logs to, and re-points it if so. **Its whole verdict
/// was one `[stdio]` line in the log** -- and in the configuration that
/// verdict is about, the log is the file being overwritten. Measured on the
/// machine with `POLTER_HOST_LOG` pinned and the process started with
/// `> that-same-file 2>&1`: the file held 207 lines, **every one of them the
/// core's**, and not a single host record survived. Nor was there a per-pid
/// log anywhere on the disk, so the host's lines were not written elsewhere;
/// they were written there and destroyed.
///
/// So "the rescue did not happen" had two possible causes with opposite
/// repairs -- `file_identity` never recognised the handle, or it recognised
/// it and nothing acted -- and **nothing in the process could tell them
/// apart**, because the only place the answer was written was the place that
/// went.
///
/// # Why a per-pid file in the log directory, and not the two obvious alternatives
///
/// **Not the log**: that is the file under discussion.
///
/// **Not `OutputDebugStringW`, and not even as an extra.** With no listener
/// attached the string is discarded, so a run with nothing watching records
/// nothing -- and whether anything listens on the test machine is not a fact
/// this port can establish from the machine it is written on. It was written
/// and then taken out again for a second reason worth recording: it needs the
/// `Win32_System_Diagnostics_Debug` feature, which this crate does not enable,
/// and **adding build surface for a channel whose value cannot be verified
/// from here is the wrong trade**. If somebody confirms a listener on the test
/// machine it is four lines and one feature; until then the file is the whole
/// of it.
///
/// **Per-pid rather than a fixed name**, and this is the part the three-way
/// classification above answers: a fixed name could itself be a redirect
/// target, which would put this file inside the very family it exists to
/// escape. **Nobody can name a pid before the process exists.** That is the
/// same argument that put a pid in the main log's name, applied to the one
/// file that has to survive when the main log does not.
///
/// **What this cannot do**, said rather than papered over: if the log
/// directory is not writable, this fails, and the only place that failure
/// could be reported is the log. That circle does not close. (It was beside
/// the exe until task 1510; `log_dir` says why it moved.)
fn write_stdio_verdict(verdict: &str) -> Option<std::path::PathBuf> {
    use std::io::Write as _;
    let name = format!("{}-stdio-{}.log", log_stem(), std::process::id());
    let path = log_dir().join(name);
    let mut line = String::from(verdict);
    line.push('\n');
    // One `write_all` of a record that already ends in its newline, for the
    // reason `log_line` sets out: a record written in two writes is one
    // another writer can be spliced into.
    let mut f = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
        .ok()?;
    f.write_all(line.as_bytes()).ok()?;
    let _ = f.flush();
    Some(path)
}

/// What is still true about libghostty's own output when this function could
/// not re-point anything.
///
/// ⚠️ **The sentence this replaces was written in advance and measured
/// false**: it said the core's log and any panic backtrace had *no sink* for
/// the run, and in the case that matters most the core wrote 193 records into
/// the very file the reader was told was empty (task 370). A **colliding**
/// handle is by definition one that already points at the log file, so
/// failing to re-point it leaves it pointing there -- with the overwriting
/// this function exists to stop, but not with silence.
///
/// **"No handle was adopted" and "the core has nowhere to write" are two
/// different facts.** They were one sentence, and the reader of this verdict
/// is somebody deciding whether their core log went missing -- so the wrong
/// one of the two sends them looking in the wrong place.
///
/// ⚠️ It says nothing about streams that were **given and name something
/// else** (a pipe, a console, another file): those were never this
/// function's to move, they are not in either count, and where they go is not
/// something this process can read back.
fn core_sink_note(missing: usize, colliding: usize) -> &'static str {
    match (missing > 0, colliding > 0) {
        // Both classes present: the collided streams still reach the log,
        // the missing ones still have nowhere to go.
        (true, true) => "The streams that collided still point at this log file and libghostty \
                         still reaches it through them (their own file pointers, so its writes \
                         may overwrite records this host appended -- that is what re-pointing \
                         them would have prevented); the streams that were missing have nowhere \
                         to go, and whatever libghostty writes to those is lost this run.",
        (true, false) => "Windows gave us no handle for those streams and this run could not \
                          give them one, so whatever libghostty writes to them -- its log, any \
                          panic backtrace -- is lost this run.",
        (false, true) => "Those streams still point at this log file, so libghostty's log and \
                          any panic backtrace do reach it; they carry their own file pointers, \
                          so its writes may overwrite records this host appended, which is what \
                          re-pointing them would have prevented.",
        // Unreachable while this is called only from the failure path (it is
        // reached only when one of the two is non-empty), but stated rather
        // than left to `unreachable!` -- a verdict is a bad place to panic.
        (false, false) => "No stream needed re-pointing.",
    }
}

fn adopt_std_handles() -> String {
    use std::os::windows::ffi::OsStrExt as _;
    use windows::Win32::Storage::FileSystem::{
        CreateFileW, FILE_APPEND_DATA, FILE_ATTRIBUTE_NORMAL, FILE_GENERIC_READ, FILE_SHARE_DELETE,
        FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_ALWAYS, OPEN_EXISTING,
    };
    use windows::Win32::System::Console::{
        GetStdHandle, SetStdHandle, STD_ERROR_HANDLE, STD_HANDLE, STD_OUTPUT_HANDLE,
    };

    let given = |id: STD_HANDLE| -> Option<windows::Win32::Foundation::HANDLE> {
        match unsafe { GetStdHandle(id) } {
            Ok(h) if !h.is_invalid() => Some(h),
            _ => None,
        }
    };

    let mut wide: Vec<u16> = log_path().as_os_str().encode_wide().collect();
    wide.push(0);

    // **The log's identity, taken through a handle that is closed again.**
    // `FILE_SHARE_DELETE` and read-only access, so asking the question changes
    // nothing about the file -- in particular it does not make the log
    // undeletable for the moment it is open, which a write handle would.
    // not the log sink: this asks the file who it is and closes it again. It
    // writes no record and must not -- the whole point is to compare an
    // identity before deciding anything, including before the sink exists.
    let log_id = unsafe {
        CreateFileW(
            PCWSTR::from_raw(wide.as_ptr()),
            FILE_GENERIC_READ.0,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            None,
            OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL,
            None,
        )
    }
    .ok()
    .and_then(|h| {
        let id = file_identity(h);
        let _ = unsafe { windows::Win32::Foundation::CloseHandle(h) };
        id
    });

    // Three classes, and the middle one is the whole of this change.
    //
    //  * **missing** -- Windows gave us nothing. Point it at the log, which is
    //    what this function has always done and what keeps libghostty's log
    //    and any panic backtrace from having no sink at all.
    //
    //  * **given, and it is the log file** -- somebody started us as
    //    `polter-host.exe > out.log 2>&1` with `POLTER_HOST_LOG` pinned to
    //    that same file, wanting one file with everything in it. Leaving that
    //    handle alone is what **destroys** the log: it carries its own file
    //    pointer, starting at 0 and advancing only by what the core writes,
    //    while `log_line` appends at the end. The core's writes then land on
    //    top of records the host already wrote. Measured on an equivalent pair
    //    of handles: of 500 host records, **~100 were gone**, and ~6 KB of the
    //    59 KB handed over never reached the file. That is not the glued-line
    //    family from task 283 -- nothing is glued, records simply cease to
    //    exist -- and the two are told apart by exactly this: overwriting
    //    loses bytes, interleaving loses none.
    //
    //    Re-pointing it at an append handle **on the same file** is not the
    //    rule below being broken; it is the rule being kept. The two reasons
    //    a given handle is left alone are that a tester asked for that file
    //    -- honoured, it is the same file -- and that an agent CLI handed us
    //    a pipe it speaks a protocol over -- excluded by construction, since
    //    a pipe has no file identity to match with.
    //
    //  * **given, and it is something else** -- a pipe, a console, another
    //    file. Left exactly alone, as before.
    let mut missing: Vec<(STD_HANDLE, &str)> = Vec::new();
    // The raw handle travels with the classification, because it is not only
    // something to re-point -- it is a handle to the log file that this
    // process already owns, and that is what rescues the host's own records
    // when the file cannot be opened a second time. See `Sink::direct`.
    let mut colliding: Vec<(STD_HANDLE, &str, windows::Win32::Foundation::HANDLE)> = Vec::new();
    let mut untouched: Vec<&str> = Vec::new();
    // **The evidence, per stream, before any of it is acted on.** This is the
    // half that settles which of the two causes a missing rescue had: an
    // identity that never matched is a `file_identity` problem, and identities
    // that matched with the stream still `left alone` is an action problem.
    // They need opposite repairs and the old verdict could not tell them
    // apart. Written to a sink the collision cannot reach; see
    // `write_stdio_verdict`.
    let mut evidence: Vec<String> = vec![format!(
        "log={} log_identity={:?}",
        log_path().display(),
        log_id
    )];
    for (id, name) in [(STD_OUTPUT_HANDLE, "stdout"), (STD_ERROR_HANDLE, "stderr")] {
        evidence.push(match given(id) {
            None => format!("{name}: not given by Windows"),
            Some(h) => format!(
                "{name}: given handle {:?} identity={:?} matches_log={}",
                h,
                file_identity(h),
                match (file_identity(h), log_id) {
                    (Some(a), Some(b)) => if a == b { "yes" } else { "no" },
                    _ => "unknown -- not a file on disk, or the log could not be opened",
                }
            ),
        });
        match given(id) {
            None => missing.push((id, name)),
            Some(h) => match (file_identity(h), log_id) {
                (Some(a), Some(b)) if a == b => colliding.push((id, name, h)),
                _ => untouched.push(name),
            },
        }
    }

    // **The host's own records get their sink here, before anything else is
    // decided.** Task 317: with the log pinned and the shell redirected onto
    // it, opening the log a second time fails, and every one of this
    // process's three log writers was an open-per-record that said nothing
    // when it failed. The handle in `colliding` is a handle to that very
    // file, so when the open fails there is a way through that does not
    // depend on opening anything.
    let installed = SINK.set(Sink::direct(colliding.first().map(|(_, _, h)| *h))).is_ok();
    let chosen = sink();
    evidence.push(format!(
        "host records go to: {}{}{}",
        chosen.origin,
        match chosen.open_error {
            Some(code) => format!(" (opening it directly failed with OS error {code})"),
            None => String::new(),
        },
        // ⚠️ Said rather than assumed. If something logged before this ran,
        // the sink was already chosen without the rescue handle, and the
        // rescue is then not in play however well it was classified.
        if installed { "" } else { " -- already chosen before this ran, so no rescue was used" },
    ));

    if missing.is_empty() && colliding.is_empty() {
        let line = "[stdio] stdout and stderr both came from whoever started us, \
                    and neither is this log file; leaving them alone";
        return with_verdict(line.to_string(), &evidence, "left alone", true, false);
    }

    // not the log sink: this handle is for `SetStdHandle`, so that the
    // *core's* stdout and stderr have somewhere to go. It is a different
    // question from where this host's own records are written, and the two
    // came apart in exactly this function -- see `log_reachable` below.
    let file = unsafe {
        CreateFileW(
            PCWSTR::from_raw(wide.as_ptr()),
            FILE_APPEND_DATA.0,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            None,
            OPEN_ALWAYS,
            FILE_ATTRIBUTE_NORMAL,
            None,
        )
    };
    let Ok(file) = file else {
        // Said out loud: from here the core's log and any backtrace have
        // nowhere to go, and the shape of that failure is silence.
        //
        // **This exit goes through `with_verdict` like the other two, and it
        // is the one that most needed to.** It was written returning a bare
        // string, so on the single path where the log file cannot be opened
        // at all -- the path on which nothing this host writes reaches
        // anybody -- the evidence was discarded. It is also the path that
        // swallows a *correctly detected* collision: `rescued` is filled in
        // below, so if the append open fails, `re-opened for append` can
        // never print no matter how right the classification was. A verdict
        // that disappears exactly when the log does is the defect this
        // function was just changed to end, one level in.
        // ⚠️ **The second half of this sentence used to be false as of task
        // 317's repair, which is why it is two sentences now.** It said "and
        // neither does this host", and that was true when every log writer
        // opened the file per record. The host now has a sink chosen above --
        // possibly the very handle this failure is about -- so saying it has
        // none would be the log lying about itself in exactly the reading
        // somebody takes when they are trying to find out why it is empty.
        //
        // ⚠️ **And the first half was false too, task 370.** It stated flatly
        // that the core's output had nowhere to go this run. What the failure
        // above establishes is that *this function* re-pointed nothing; where
        // the core writes was decided before we ran, by whoever started us.
        // `core_sink_note` answers that from the classification instead of
        // asserting it.
        let why = format!(
            "[stdio] {} missing or colliding, and the log file could not be opened for them; \
             nothing below ran, so no handle was adopted or rescued. {} This host's own \
             records are unaffected and are going to {}",
            missing
                .iter()
                .map(|(_, n)| *n)
                .chain(colliding.iter().map(|(_, n, _)| *n))
                .collect::<Vec<_>>()
                .join(" and "),
            core_sink_note(missing.len(), colliding.len()),
            sink().origin
        );
        // `log_reachable` is now a question about the sink rather than about
        // this open: the two came apart when the host stopped depending on
        // opening the file a second time.
        let reachable = sink().file.is_some();
        return with_verdict(
            why,
            &evidence,
            "could not open the log for the streams; nothing acted on them",
            reachable,
            true,
        );
    };

    let mut adopted: Vec<&str> = Vec::new();
    let mut rescued: Vec<&str> = Vec::new();
    let mut refused: Vec<&str> = Vec::new();
    for (id, name) in missing.iter().copied() {
        match unsafe { SetStdHandle(id, file) } {
            Ok(()) => adopted.push(name),
            Err(_) => refused.push(name),
        }
    }
    for (id, name, _) in colliding.iter().copied() {
        match unsafe { SetStdHandle(id, file) } {
            Ok(()) => rescued.push(name),
            Err(_) => refused.push(name),
        }
    }

    let mut line = String::from("[stdio]");
    if !adopted.is_empty() {
        line.push_str(&format!(" no console: {} now point at this log file;", adopted.join(" and ")));
    }
    if !rescued.is_empty() {
        // **The loudest line this function can write**, because the person it
        // is for is the person who pinned the log and redirected onto it, and
        // the thing they were about to read would have been missing a fifth of
        // itself with nothing to say so.
        line.push_str(&format!(
            " {} was handed to us already pointing at THIS log file with its own file pointer,              which would have overwritten records this host appended; re-opened for append so              both writers land at the end;",
            rescued.join(" and ")
        ));
    }
    if !untouched.is_empty() {
        line.push_str(&format!(" {} came from whoever started us and names something else; left alone;", untouched.join(" and ")));
    }
    if !refused.is_empty() {
        line.push_str(&format!(" SetStdHandle refused {};", refused.join(" and ")));
    }
    line.pop();
    // Trouble when a stream could not be re-pointed, or when one had to be
    // rescued from overwriting the log: either is worth the sidecar even for
    // a one-shot action. Adopting a missing stream is the ordinary case.
    let trouble = !refused.is_empty() || !rescued.is_empty();
    with_verdict(line, &evidence, "acted", true, trouble)
}

/// Put the verdict where the collision cannot reach it, and say in the log
/// line where that copy went.
///
/// **The pointer matters as much as the copy.** A second file nobody knows
/// about is a second file nobody reads; the person looking at a log that has
/// been overwritten needs the sentence that tells them where the surviving
/// copy is -- and that sentence, in the case that matters, is exactly the one
/// that did not survive. So it is written in both, and the one that survives
/// is self-contained.
///
/// **`trouble` decides whether a one-shot `+action` writes the sidecar at
/// all** (task 1510). Every `+hook` and `+statusline` run used to leave a
/// `-stdio-<pid>.log` beside its log, which was half of the 606 pairs the
/// test machine collected in a day; the verdict on those runs is the ordinary
/// "left alone", and it is in the shared log line anyway. The GUI and the
/// resident actions write the sidecar exactly as before.
fn with_verdict(
    line: String,
    evidence: &[String],
    outcome: &str,
    log_reachable: bool,
    trouble: bool,
) -> String {
    let full = format!("[stdio] verdict={outcome}; {} ;; {line}", evidence.join("; "));
    if log_is_shared() && !trouble && log_reachable {
        return format!("{line} [one-shot command and nothing went wrong: no stdio sidecar written]");
    }
    match write_stdio_verdict(&full) {
        // **"also" is right on two exits and wrong on the third.** The exit
        // where the log file could not be opened is the one where this string
        // returns to a `logf!` that cannot write either -- there the sidecar
        // is not a second copy, it is the only one, and a reader told "also
        // written to" goes looking for a first copy that was never made.
        Some(p) if log_reachable => format!("{line} [verdict also written to {}]", p.display()),
        Some(p) => format!(
            "{line} [this line has nowhere to go, so {} is the ONLY record of it]",
            p.display()
        ),
        // Said out loud: from here the only copy of this reading is in the
        // file the reading is about, which is the state this whole change
        // exists to leave behind.
        None => format!("{line} [could NOT write the surviving copy of this verdict; \
                         if this log is the file in question, this line is all there is]"),
    }
}

/// Start the log file with a UTF-8 byte order mark.
///
/// # The log was never written wrong; it was read wrong
///
/// `log_line` hands a Rust `String` to `write_all`, which writes its UTF-8
/// bytes and nothing else -- there is no re-encoding anywhere in this host.
/// So a line reading `commit="浣犲搱濂?"` is not a mangled write. It is a
/// correct file **decoded as GBK**, which is what several standard Windows
/// tools do by default on a Chinese system: Windows PowerShell 5.1's
/// `Get-Content` uses the ANSI code page unless told otherwise, and so does
/// `type` in a console whose code page is 936.
///
/// **The trailing `?` is the tell**: it is a lossy replacement, which only
/// happens on the way *in*, not on the way out.
///
/// # So why change anything
///
/// Because "the file is fine, you read it wrong" is a fact that has to be
/// known before it helps, and the person reading a log at 3am does not know
/// it. **A three-byte mark makes the file say what it is**, and the same
/// tools then decode it correctly with no argument: PowerShell, Notepad, VS
/// Code and Windows' own editors all honour it.
///
/// **What it costs**, said plainly: the three bytes sit at the start of the
/// first line, so a `findstr` pattern anchored to the very beginning of the
/// file will not match. The first line is the startup banner, which nobody
/// anchors to.
fn write_log_bom() {
    use std::io::Write as _;
    // not the log sink: this makes the file and stamps its first three bytes.
    // Two reasons it cannot go through `Sink`, and the second is the one that
    // matters. **It truncates on purpose** -- the mark has to be the first
    // bytes of a fresh file, and the sink is append-only by design. And it
    // runs *before* `adopt_std_handles`: asking for the sink here would
    // choose it early, without the handle that rescues the case task 317
    // measured, and `SINK.set` would then quietly fail. ⚠️ **A writer that
    // moves onto the sink too early does not break loudly -- it disables the
    // rescue and looks fine**, which is why this exemption is written out
    // rather than left as an oversight to be tidied up later.
    if let Ok(mut f) = std::fs::File::create(log_path()) {
        let _ = f.write_all("\u{feff}".as_bytes());
    }
}

/// Leave with a non-zero exit code, having already said why in the log.
///
/// # What this replaces
///
/// Every fatal path in `main` ended in a bare `return`, and a `return` from
/// `main` is exit **0**. Seven of the eight had just written a line beginning
/// `FATAL`; the eighth is a `+action` the core did not recognise. **All eight
/// told the log they had failed and told the operating system they had
/// succeeded.**
///
/// It surfaced as a smaller question -- `polter-host.exe +bogus-action-xyz`
/// exiting 0 -- and the smaller question had a bigger answer: an unrecognised
/// action is one of eight, and the others include *could not load
/// libghostty*, *could not create the first frame* and *could not create the
/// first tab*. **Those are exactly the failures the "silent death"
/// investigations in `status.md` were about**, and every launcher, script and
/// scheduled task that checked the exit code was told they had gone fine.
///
/// # Why `exit` rather than returning an `ExitCode` from `main`
///
/// Returning `ExitCode` is the tidier Rust, and it would touch the success
/// path -- every implicit fall-through would have to name a value. **The
/// criterion for this change is that a successful run is unchanged, byte for
/// byte and code for code**, and the cheapest way to be sure of that is to
/// not edit the success path at all. Nothing here owns a resource whose
/// destructor matters at this point: the process is ending either way, and it
/// was ending either way before this too.
///
/// **The log line stays where it is.** This is about the exit code alone;
/// what a failure *says* is task 207's subject and is answered separately.
fn die() -> ! {
    std::process::exit(1)
}

/// Tell the person why Polter is about to close, before it does (#18).
///
/// **Before this, the window flashed and vanished** and the reason was only
/// in the log. The reason shown is the one the core recorded for the surface
/// that failed (`ghostty_app_last_error`): the error, and what the failing
/// code knew at that moment -- on a machine whose driver refuses the OpenGL
/// version the renderer needs, the driver's own name and the version it
/// offered. **Nothing about OpenGL is written here**, because the next
/// failure may have another cause and the box would then be wrong.
///
/// Modal and before `die`: the process must not exit while the box is up,
/// and the log line comes first so the log says a box was shown even if
/// nobody is there to close it.
fn first_tab_failed(app: ffi::App) {
    let reason = last_error(app);
    let reason = if reason.is_empty() {
        // Said as what it is: the core did not record one, which is itself
        // worth knowing -- not dressed up as a cause.
        i18n::tr("No reason was recorded.").to_string()
    } else {
        reason
    };
    // The software-rendering retry says so: the reason below is then
    // llvmpipe's, and the driver that refused first is in the log (#18).
    let reason = match software_render::retry_of() {
        Some(_) => format!("{}\n\n{}", i18n::tr("Polter already started again with software rendering (GALLIUM_DRIVER=llvmpipe), and that failed as well."), reason),
        None => reason,
    };
    let text = format!(
        "{}\n\n{}\n\n{}",
        i18n::tr("Polter could not open its first terminal and will close."),
        reason,
        i18n::tr("The full log is at {}").replace("{}", &log_path().display().to_string()),
    );
    // process-wide: this is the last thing the process does, and the only
    // window it has is about to go
    plogf!("[fatal] first tab failed; showing: {}", text.replace('\n', " | "));
    let body: Vec<u16> = text.encode_utf16().chain(Some(0)).collect();
    let title: Vec<u16> = "Polter".encode_utf16().chain(Some(0)).collect();
    unsafe {
        windows::Win32::UI::WindowsAndMessaging::MessageBoxW(
            None,
            windows::core::PCWSTR(body.as_ptr()),
            windows::core::PCWSTR(title.as_ptr()),
            windows::Win32::UI::WindowsAndMessaging::MB_OK
                | windows::Win32::UI::WindowsAndMessaging::MB_ICONERROR,
        );
    }
}

/// `ghostty_app_last_error`: why the last surface could not be created, or
/// "" when the core recorded nothing.
fn last_error(app: ffi::App) -> String {
    unsafe {
        let p = (api().app_last_error)(app);
        if p.is_null() {
            String::new()
        } else {
            std::ffi::CStr::from_ptr(p).to_string_lossy().into_owned()
        }
    }
}

/// Give this thread a name Windows itself will hand back, and say so in the
/// log.
///
/// ⚠️ **Two halves, and the second one is the one that gets read.**
/// `SetThreadDescription` puts the name where a debugger and
/// `NtQueryInformationThread(ThreadNameInformation)` can find it -- neither of
/// which is reachable from `Get-Process`. So the tid and the name also go into
/// the log, once, as a line anybody can grep. **A process with 39 threads and
/// two identifiable ones cannot answer "is this a cycle or is it congestion"**,
/// and that is the question this exists for.
///
/// **Instrument only**: it records, it does not change what any thread does.
/// Unconditional on purpose -- a naming call inside an `if` would be a naming
/// call that changes which branch a reader is looking at.
pub fn name_this_thread(name: &str) {
    use windows::Win32::System::Threading::{
        GetCurrentThread, GetCurrentThreadId, SetThreadDescription,
    };
    let wide: Vec<u16> = name.encode_utf16().chain(Some(0)).collect();
    let set = unsafe {
        SetThreadDescription(GetCurrentThread(), windows::core::PCWSTR(wide.as_ptr()))
    };
    let tid = unsafe { GetCurrentThreadId() };
    // process-wide: a thread is a fact about the process, not about a window
    plogf!(
        "[thread] tid={} name={} described={}",
        tid,
        name,
        if set.is_ok() { "yes" } else { "no" }
    );
}

/// This program's own flags, as `polter_cliargs::host_flags` read them from
/// the command line. **The only way anything here reads one**: a flag read
/// straight out of `std::env::args()` is one the table does not know about,
/// and the table is what the core and the refusal below both go by (#21).
static HOST_FLAGS: std::sync::OnceLock<polter_cliargs::HostFlags> = std::sync::OnceLock::new();

pub fn host_flags() -> &'static polter_cliargs::HostFlags {
    // `main` sets it, after refusing a command line it cannot read; this
    // fallback only runs where `main` did not (tests), and reads the same way.
    HOST_FLAGS.get_or_init(|| polter_cliargs::host_flags(std::env::args()).unwrap_or_default())
}

/// A command line with a host flag this program does not know, or one under
/// its old name, **stops here, and says which argument**.
///
/// Not a warning and carry on: a misspelt `--polter-host-…` is skipped by the
/// core by design, so if this side also let it pass, the flag would be read by
/// nobody and reported by nobody -- #21 itself, under a new prefix. Exit code
/// 2 so a script sees it; a box for a person, stderr for a CLI action, whose
/// terminal would be written over by a box that it cannot see anyway.
fn refuse_command_line(why: &polter_cliargs::Rejection) -> ! {
    let text = format!("Polter was not started: {why}");
    // process-wide: this is before any window exists, and it is about the
    // process's own command line
    plogf!("[cli] refused: {why}");
    if cli_action_requested() {
        use std::io::Write as _;
        let _ = std::io::stderr().write_all(format!("{text}\n").as_bytes());
    } else {
        let body: Vec<u16> = text.encode_utf16().chain(Some(0)).collect();
        let title: Vec<u16> = "Polter".encode_utf16().chain(Some(0)).collect();
        unsafe {
            windows::Win32::UI::WindowsAndMessaging::MessageBoxW(
                None,
                windows::core::PCWSTR(body.as_ptr()),
                windows::core::PCWSTR(title.as_ptr()),
                windows::Win32::UI::WindowsAndMessaging::MB_OK
                    | windows::Win32::UI::WindowsAndMessaging::MB_ICONERROR,
            );
        }
    }
    std::process::exit(2);
}

/// Polter's icon, resource 1 in `polter.rc`, at the size Windows uses for a
/// large (`big`) or small icon (task 1510). Null when it cannot be loaded --
/// a build whose resource compiler did not run -- and a null class icon is
/// the generic one, which is what every window had before.
///
/// **Every top-level window class with a title bar takes it**: `PolterHost`
/// (the frame), `PolterSettingsWindow`, `PolterInspector` and
/// `PolterProjectPicker`. Every other class this host registers is a child
/// (`WS_CHILD`) or a tool window (`WS_EX_TOOLWINDOW`), neither of which shows
/// an icon anywhere. `notify.rs` loads the same resource for the
/// notification area.
///
/// `LR_SHARED`: the system owns the handle and hands back the same one for
/// the same size, so asking more than once costs nothing and nothing has to
/// free it.
/// The application's icon at `px` square, for About (task 1550). Shared,
/// like [`app_icon`]'s.
pub fn app_icon_at(px: i32) -> windows::Win32::UI::WindowsAndMessaging::HICON {
    use windows::Win32::UI::WindowsAndMessaging::{LoadImageW, HICON, IMAGE_ICON, LR_DEFAULTCOLOR, LR_SHARED};
    let hinst = unsafe { GetModuleHandleW(None) }.ok().map(HINSTANCE::from);
    match unsafe { LoadImageW(hinst, PCWSTR(1 as _), IMAGE_ICON, px, px, LR_DEFAULTCOLOR | LR_SHARED) } {
        Ok(h) => HICON(h.0),
        Err(_) => HICON::default(),
    }
}

pub fn app_icon(big: bool) -> windows::Win32::UI::WindowsAndMessaging::HICON {
    use windows::Win32::UI::WindowsAndMessaging::{
        GetSystemMetrics, LoadImageW, HICON, IMAGE_ICON, LR_DEFAULTCOLOR, LR_SHARED, SM_CXICON,
        SM_CXSMICON, SM_CYICON, SM_CYSMICON,
    };
    let hinst = unsafe { GetModuleHandleW(None) }.ok().map(HINSTANCE::from);
    let (cx, cy) = if big {
        unsafe { (GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON)) }
    } else {
        unsafe { (GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON)) }
    };
    match unsafe { LoadImageW(hinst, PCWSTR(1 as _), IMAGE_ICON, cx, cy, LR_DEFAULTCOLOR | LR_SHARED) } {
        Ok(h) => HICON(h.0),
        Err(e) => {
            // process-wide: one resource for the whole process
            plogf!("[icon] could not load icon resource 1 at {cx}x{cy}: {e}; the generic icon shows instead");
            HICON::default()
        }
    }
}

fn main() {
    // **Only the instance that owns the log clears it.** These two statements
    // used to run unconditionally, above everything -- including above the
    // point where this program first looks at its own command line -- so a
    // `+mcp` child deleted the GUI's pinned log before it knew it was a CLI
    // action at all. See `owns_the_log`.
    // **A software-rendering retry (#18) waits for the process that gave
    // up, and keeps its log**: the lines saying why it was started are the
    // ones that process just wrote.
    let waited = software_render::wait_for_the_one_that_gave_up();
    software_render::forget_retry_var();
    if owns_the_log() && waited.is_none() {
        let _ = std::fs::remove_file(log_path());
        // **Before the first line, and before the panic hook.** A mark written
        // later would sit in the middle of the file, where it is not a mark but
        // a stray character.
        write_log_bom();
    }
    // **After the mark and before the hook**, for the two reasons written on
    // the function. Its verdict is logged below rather than here, because
    // there is no banner above this point to attribute a line to.
    let stdio = adopt_std_handles();
    // **First, ahead of the banner.** Everything below can panic, and a panic
    // before the hook is installed leaves exactly the evidence the last two
    // silent deaths left: none.
    install_panic_hook();
    logf!(
        "=== Polter host (Windows) === pid={} log={}",
        std::process::id(),
        log_path().display()
    );
    logf!("{stdio}");
    software_render::announce(waited);
    if owns_the_log() {
        start_log_sweep();
    }
    // **The UI thread names itself first**, so the tid in every later
    // `[thread]` line has something to be compared against.
    name_this_thread("polter-ui");
    // **Before anything reads a flag**, and after the log exists to say why.
    match polter_cliargs::host_flags(std::env::args()) {
        Ok(f) => {
            let _ = HOST_FLAGS.set(f);
        }
        Err(why) => refuse_command_line(&why),
    }
    maybe_panic_test();

    if host_flags().has("draw-on-paint") {
        DRAW_ON_PAINT.store(1, Ordering::Relaxed);
        logf!("NOTE: --polter-host-draw-on-paint enabled (main-thread draw; see status.md)");
    }

    log_build_identity();
    log_testing_notes();

    let api_box = match load_api() {
        Some(a) => Box::leak(Box::new(a)),
        None => {
            logf!("FATAL could not load libghostty");
            die();
        }
    };
    API.store(api_box as *mut Api as *mut c_void, Ordering::Release);

    // **As early as the core can be asked, and before anything uses it.** The
    // verdict is worth most to a reader who has not yet started explaining a
    // symptom to themselves -- once "this feature was never written" is in
    // their head, a line further down the log is read as being about
    // something else.
    {
        let info = unsafe { (api_box.info)() };
        let version = if info.version.is_null() || info.version_len == 0 {
            String::new()
        } else {
            let bytes =
                unsafe { std::slice::from_raw_parts(info.version as *const u8, info.version_len) };
            String::from_utf8_lossy(bytes).into_owned()
        };
        log_pairing(&version);
    }

    unsafe {
        // Proves ghostty-vt.dll is not merely loaded but callable, and that
        // the width table the IME needs is reachable from here.
        // U+4F60 (你) must be 2 cells; 'A' must be 1.
        let wide = (api_box.codepoint_width)(0x4F60);
        let narrow = (api_box.codepoint_width)(0x41);
        logf!(
            "vt width table: U+4F60 -> {} cells, 'A' -> {} cells",
            wide, narrow
        );
    }

    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }

    // **Turn on libghostty's own logging before initialising it.**
    //
    // `dev-docs/windows/status.md` carried this as a debt -- "libghostty's log is
    // invisible on the test machine, so every real-machine failure costs a
    // guess" -- and it was promoted to a blocker the moment a hang landed
    // *inside* `ghostty_surface_free`, where the only thing that can say what
    // it is waiting on is the core itself.
    //
    // It turns out not to need any change to the core. `global.zig` reads
    // `GHOSTTY_LOG` and parses it into `GlobalState.Logging`, whose `stderr`
    // field **defaults to false for lib artifacts** (`app_runtime == .none`)
    // and whose only other sink is macOS unified logging -- which on Windows
    // leaves no sink at all. Setting the variable turns stderr back on, and
    // `adopt_std_handles` above has already pointed stderr at the log file
    // when nobody gave us one, so the lines land where the rest of the log is.
    //
    // ⚠️ **This used to read "this host is a console subsystem binary".** That
    // stopped being true when the GUI subsystem was adopted, and it is now
    // not even a question with one answer: there are two binaries, one of
    // each subsystem (see the module note at the top). The sentence sat in
    // the middle of the paragraphs about `+chat` and stderr -- **so whoever
    // came to investigate the dead chat tab would read, at the place closest
    // to the cause, a sentence that ruled the cause out.**
    //
    // An existing value is left alone: whoever set it meant it.
    //
    // # Everything above stops applying under a `+action`
    //
    // **Read this before deleting the guard below.** The person most likely
    // to delete it is the one who arrives here wanting exactly what the
    // paragraphs above argue for: they are debugging `+chat`, they can see no
    // core logging, and turning it back on is one line away.
    //
    // What happens when they do is not "more output". `+chat` is a
    // **full-screen TUI drawing on this same stderr**, so a log line is
    // painted into the middle of it. The symptom is a chat window with
    // debris in it, which reads as a broken TUI -- so the change that caused
    // it is the last place anyone looks.
    //
    // **The escape hatch is already here and needs no edit**: the `Ok` arm
    // above honours an explicit `GHOSTTY_LOG`. Set it in the environment for
    // the run you are debugging, and redirect stderr somewhere the TUI is
    // not. That gets the logging without leaving it on for every user who
    // opens the chat.
    //
    // This host's own log file is unaffected either way -- `logf!` writes
    // there, not to stderr -- so a `+action` still leaves a record.
    match std::env::var("GHOSTTY_LOG") {
        Ok(v) => logf!("GHOSTTY_LOG already set to {:?}; leaving it", v),
        Err(_) if cli_action_requested() => {
            // process-wide: a logging sink for the whole process, decided
            // before any window exists
            plogf!("[cli] +action: leaving GHOSTTY_LOG unset so the TUI owns stderr");
        }
        Err(_) => {
            std::env::set_var("GHOSTTY_LOG", "stderr");
            logf!("GHOSTTY_LOG=stderr (core logging to this process's stderr)");
        }
    }

    // **Before `ghostty_init`, because the core reads it during startup.**
    announce_resources_dir();

    // ghostty_init takes (argc, argv); argv is a non-optional pointer on the
    // Zig side, so hand it a real one rather than null.
    //
    // **This argv is not where the core gets our arguments on Windows.**
    // `global.zig` takes the real command line from `GetCommandLineW()` on
    // this target, because `std.process.Args.Vector` there is a WTF-16
    // command-line string and not an argv array. This pair is still passed
    // because the parameter is non-optional; it is not read.
    let arg0 = CString::new("polter-host.exe").unwrap();
    let argv: [*const std::os::raw::c_char; 2] = [arg0.as_ptr(), std::ptr::null()];
    // The menu's language choice rides in on `LANG` and is taken back out
    // before any shell can inherit it; `language.rs` says why that is safe.
    language::apply_before_init();
    let rc = unsafe { (api_box.init)(1, argv.as_ptr()) };
    language::restore_after_init();
    logf!("ghostty_init -> {}", rc);
    if rc != 0 {
        logf!("FATAL ghostty_init failed");
        die();
    }

    // **A `+action` ends here, and the call does not come back.**
    //
    // The same line `macos/Sources/App/main.swift` has. It is placed after
    // `ghostty_init` because that is what fills in `global.action()` -- before
    // it there is nothing to run -- and before any window is made, because a
    // CLI action is a terminal program and has no window.
    //
    // Until `global.zig` was taught to read `GetCommandLineW()` this was inert
    // on Windows: the core parsed an action out of an empty string and got
    // null, so `polter-host.exe +chat` opened an ordinary shell. That is the
    // half of "terminal group chat does nothing" that is on this side.
    if cli_action_requested() {
        // **The cost of `owns_the_log`, paid back where it is felt.** This
        // process ignored `POLTER_HOST_LOG` on purpose so it could not delete
        // the log of whoever set it -- but the person who set it did so in
        // order to read it, and to them an ignored pin is indistinguishable
        // from a log that vanished. So it is said, once, to the one stream a
        // `+action` may use.
        //
        // **Only when the pin was actually ignored.** With no pin there is
        // nothing surprising to report, and `+chat` is a full-screen TUI that
        // owns stderr from here on -- an unconditional line would scribble on
        // it for no reader's benefit. ⚠️ Never stdout: `+mcp` speaks JSON-RPC
        // over it.
        if std::env::var("POLTER_HOST_LOG").is_ok() {
            use std::io::Write as _;
            // One write, same as every other record: on this platform stderr
            // may *be* the log file (`adopt_std_handles`), and `std::io::Stderr`
            // does no buffering of its own, so `writeln!` here would put the
            // newline in a write of its own like everywhere else.
            let note = format!(
                "Polter: this is a +action, so POLTER_HOST_LOG was left alone \
                 and this process logs to {}\n",
                log_path().display()
            );
            let _ = std::io::stderr().write_all(note.as_bytes());
        }
        // process-wide: a CLI action runs before any window exists, and this
        // path never makes one
        plogf!("[cli] a CLI action was asked for; handing over to the core");
        unsafe { (api_box.cli_try_action)() };
        // Reached only if the core found nothing to run -- an argument this
        // side read as naming an action and the core did not. **Said out loud
        // rather than falling through into a window**, because a typo that
        // silently opens a terminal looks like the action ran.
        // process-wide: same path, still no window -- that is what the line says
        plogf!("[cli] the core did not recognise it; not opening a window");
        die();
    }

    // **Before any window exists**: the taskbar takes a process's identity
    // from its first window, and a toast needs that identity registered
    // (`toast.rs`, task 1551).
    toast::register();

    // **Files, command line, the files those name, `finalize` -- in one call
    // that `reload.rs` makes too.** The command line is the part this host
    // never loaded until #21: every `--key=value` was dropped without a word,
    // and since `poltergeist-register-mcp` defaults to on, "ignored" meant
    // "on". The host's own flags are under `--polter-host-`, which the core
    // skips; anything else it does not know becomes a diagnostic, and
    // diagnostics open the settings window at General › Advanced below
    // (`general_ui::config_changed`).
    // Why there is no way to write this sequence out here: `ConfigLoader`.
    let config = unsafe { api_box.config_loader.load_config() };
    CONFIG.store(config, Ordering::Release);
    logf!("config ready ({:?})", config);
    // The log sweep has been waiting for these (`start_log_sweep`).
    read_log_limits();

    let rt = RuntimeConfig {
        userdata: std::ptr::null_mut(),
        supports_selection_clipboard: false,
        wakeup_cb: cb_wakeup,
        action_cb: action_cb_told,
        read_clipboard_cb: cb_read_clipboard,
        confirm_read_clipboard_cb: cb_confirm_read_clipboard,
        write_clipboard_cb: cb_write_clipboard,
        close_surface_cb: cb_close_surface,
    };

    let app = unsafe { (api_box.app_new)(&rt, config) };
    if app.is_null() {
        logf!("FATAL ghostty_app_new returned null");
        die();
    }
    APP.store(app, Ordering::Release);
    logf!("ghostty_app_new -> {:?}", app);
    // Before the first surface, so it starts on the right side of
    // `theme = light:...,dark:...` instead of being reloaded onto it.
    crate::theme::tell_core_color_scheme("startup");

    // ---- windows ----
    //
    // Two classes. The frame owns the tab strip and the window state; each tab
    // is a child of the frame and owns exactly one surface. CS_OWNDC lives on
    // the *surface* class, because that is the window wgl.zig takes and keeps
    // a DC for (Contract 1).
    let hinst: HINSTANCE = unsafe { GetModuleHandleW(None).unwrap().into() };

    let frame_class = w!("PolterHost");
    let wc = WNDCLASSEXW {
        cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
        style: CS_HREDRAW | CS_VREDRAW,
        lpfnWndProc: Some(wndproc),
        hInstance: hinst,
        lpszClassName: frame_class,
        hbrBackground: HBRUSH(std::ptr::null_mut()),
        hCursor: unsafe { LoadCursorW(None, IDC_ARROW).unwrap_or_default() },
        // The taskbar button, Alt+Tab and the title bar take these.
        hIcon: app_icon(true),
        hIconSm: app_icon(false),
        ..Default::default()
    };
    if unsafe { RegisterClassExW(&wc) } == 0 {
        logf!("FATAL RegisterClassExW(frame) failed");
        die();
    }

    let surf_class = w!("PolterSurface");
    let wc2 = WNDCLASSEXW {
        cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
        // Contract 1: per-window DC, because wgl.zig keeps the HDC.
        style: CS_OWNDC | CS_HREDRAW | CS_VREDRAW,
        lpfnWndProc: Some(tabs::surface_wndproc),
        hInstance: hinst,
        lpszClassName: surf_class,
        // Contract 2 (belt and braces): no class background brush at all.
        hbrBackground: HBRUSH(std::ptr::null_mut()),
        hCursor: unsafe { LoadCursorW(None, IDC_ARROW).unwrap_or_default() },
        ..Default::default()
    };
    if unsafe { RegisterClassExW(&wc2) } == 0 {
        logf!("FATAL RegisterClassExW(surface) failed");
        die();
    }

    if !inspector::register_class(hinst) {
        logf!("FATAL RegisterClassExW(inspector) failed");
        die();
    }

    let Some(hwnd) = create_frame(hinst, true) else {
        logf!("FATAL could not create the first frame");
        die();
    };

    // A static prompt cannot distinguish "renderer still drawing" from
    // "renderer frozen" -- Windows blits the client area during a move either
    // way. --polter-host-clock types a ticking clock into the shell so the screen has
    // something that visibly advances.
    // `--polter-host-ops-delay=N`: hold each queued op N milliseconds before running it.
    //
    // **A stopwatch on the existing path, not a second path.** It is what
    // makes "move the focus between queueing and running" an experiment
    // somebody can actually perform: without it the two happen in the same
    // millisecond and there is no interval to act in. See `tabs::set_ops_delay`
    // for why the delay is applied to running rather than to queueing -- the
    // other version of this hook reads identically and makes every experiment
    // that uses it vacuous.
    if let Some(v) = host_flags().value("ops-delay").map(str::to_owned) {
        match v.parse::<u64>() {
            Ok(ms) => tabs::set_ops_delay(ms),
            // process-wide: an argument the process was started with, before
            // any window exists to attribute it to
            Err(_) => plogf!("[ops] --polter-host-ops-delay={:?} is not a number; the hook stays off", v),
        }
    }

    if host_flags().has("clock") {
        tabs::set_initial_input(
            "powershell -NoProfile -Command \"while($true){Get-Date -Format HH:mm:ss.fff; \
             Start-Sleep -Milliseconds 250}\"\r\n",
        );
        logf!("--polter-host-clock: the first tab will run a ticking clock");
    }

    // ---- put the window back where it was
    //
    // **After `ShowWindow`, because the geometry is only read while the window
    // is visible** -- and the same rule applies to writing it, so restoring
    // into a hidden window would be saved back as nothing.
    //
    // The two halves are gated separately, the way `LastWindowPosition` does
    // it: a person who wrote `window-position-x` into their config asked for
    // that position every launch, and handing them the place they dragged it
    // to last time is not what they asked for. **`config_get` returning false
    // is the "they did not set it" signal** -- `?i16` reports false when null.
    {
        let mut px: i16 = 0;
        let key = "window-position-x";
        let has_x = unsafe {
            (api().config_get)(config, &mut px as *mut i16 as *mut c_void, key.as_ptr(), key.len())
        };
        let mut py: i16 = 0;
        let key = "window-position-y";
        let has_y = unsafe {
            (api().config_get)(config, &mut py as *mut i16 as *mut c_void, key.as_ptr(), key.len())
        };
        // **The size half cannot use `initial_size`, and the reason is a
        // one-way implication.** `Surface.zig:2017` returns early unless
        // *both* `window-width` and `window-height` are set, so the action
        // never arrives for someone who configured only the width -- and
        // reading its absence as "no size configured" would then let the
        // remembered size overwrite the half they did configure. "The action
        // came, so they set it" is true; "the action did not come, so they
        // did not" is not.
        //
        // So both are read here, the same way the position is. **The test is
        // the value, not the return, and that difference is not an
        // inconsistency**: `window-width` is `u32 = 0` and always readable, so
        // 0 is its "unset" -- a zero-wide window is not a thing anyone asks
        // for. `window-position-x` is `?i16`, where 0 is a position somebody
        // may well want, so there the *return value* is the only honest
        // signal.
        let mut cw: u32 = 0;
        let key = "window-width";
        let _ = unsafe {
            (api().config_get)(config, &mut cw as *mut u32 as *mut c_void, key.as_ptr(), key.len())
        };
        let mut ch: u32 = 0;
        let key = "window-height";
        let _ = unsafe {
            (api().config_get)(config, &mut ch as *mut u32 as *mut c_void, key.as_ptr(), key.len())
        };
        let configured_size = cw != 0 || ch != 0;
        wlogf!(hwnd, 
            "[session] config: window-position set={} ({},{}), window-size set={} ({}x{}), \
             initial_size seen={}",
            has_x || has_y,
            px,
            py,
            configured_size,
            cw,
            ch,
            tabs::window(hwnd).map(|w| w.initial.is_some()).unwrap_or(false)
        );
        session::restore(hwnd, !(has_x || has_y), !configured_size);
    }

    // Old shots are the core's to clear, by the person's settings
    // (`poltergeist-shots-keep-days` / `-max-mb`, task 1511): its sweep asks
    // this host for the directory (`shot_agent`'s `directory`) and deletes
    // only the names this host gives them. A fixed week here as well would
    // overrule a setting of more.
    // The screenshot hotkey and the mouse trigger.
    shot::init();

    // Before the first tab, because the first tab can be closed. `reopen.rs`
    // keeps the stack and `tabs.rs` builds the tabs; this is the one line
    // where the two are introduced.
    tabs::install_reopen_opener();
    // process-wide: one closed-tab stack for the whole process, installed once
    // at startup -- there is no window for this line to belong to, and the
    // stack it reports is shared by all of them
    plogf!("[reopen] opener installed; stack {:?}", reopen::stack_depth());

    // ---- first tab ----
    if !tabs::create_tab(hwnd, app, hinst) {
        // A driver that refused the OpenGL version may be Mesa's, which has
        // a software rasteriser: start again with it, once (#18). Returns
        // only when it did not.
        software_render::restart_or_return(&last_error(app));
        first_tab_failed(app);
        logf!("FATAL could not create the first tab");
        die();
    }
    tabs::layout(hwnd);
    logf!("tab count = {}", tabs::count(hwnd));

    // TSF is stood up against the first tab's window; every later tab is
    // associated with the same document manager as it is created.
    let first = tabs::active_hwnd(hwnd);
    if !first.0.is_null() && ime_init(first) {
        // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
        plogf!("[ime] TSF up; switch to a Chinese IME and type");
        unsafe {
            let _ = SetFocus(Some(first));
        }
    } else {
        // process-wide: TSF is one per thread -- one manager, one document, one context for the whole process; this line reports a step of that single setup
        plogf!("[ime] TSF init FAILED -- terminal still works, IME does not");
    }

    // ---- the control room at launch (task 1581) ----
    //
    // This host restores no tabs (`session.rs` brings back the window's
    // place, not what was in it), so a launch here has always restored no
    // terminal and no control room, and the window above is the one window
    // `initial-window` asks for. The tab just made is the empty terminal;
    // the control room goes in front of it through the menu's own path.
    let at_launch = polter_control_room::rules::at_launch(control_room_at_launch(), 0, false, true);
    wlogf!(hwnd, "[launch] control room at launch: {:?}", at_launch);
    match at_launch {
        polter_control_room::rules::AtLaunch::OwnWindow => tabs::post_op(hwnd, tabs::Op::ToggleControlRoom, "launch"),
        // Neither arises here: see above.
        polter_control_room::rules::AtLaunch::FirstTabBehind | polter_control_room::rules::AtLaunch::Nothing => {}
    }

    // The self-test drives the same entry point the accelerators do, so a
    // green run is evidence about the action path, not about the keyboard.
    // Each step logs observable state before and after, so the log alone
    // says whether the window actually changed -- "returned true" is not
    // the same claim as "the window moved".
    // `--polter-host-striptest`: the tab strip drives itself and prints what
    // it did. See `strip::script_step`.
    let striptest = host_flags().has("striptest");
    let mut strip_step = 0usize;
    let mut strip_running = striptest;
    if striptest {
        logf!("--polter-host-striptest: the strip will exercise itself, one step per ~0.6s");
    }

    // `--polter-host-qttest`: the quick terminal drops in and out on its own,
    // printing the monitor and the work area it chose alongside the result.
    let qttest = host_flags().has("qttest");
    let mut qt_step = 0usize;
    let mut qt_running = qttest;
    if qttest {
        logf!("--polter-host-qttest: the quick terminal will exercise itself");
    }

    // `--polter-host-write-settings-fixture=<path>`: emit the file the Zig test
    // reads, from the product's own writer, and exit. **The fixture has to
    // come out of the shipped binary**; one generated by a copy of the code
    // proves the copy. The path rides after `=`: in the next argument the core
    // would read it as a config field (see `polter_cliargs::HOST_PREFIX`).
    if let Some(path) = host_flags().value("write-settings-fixture") {
        let ok = plugins::write_fixture(path);
        std::process::exit(if ok { 0 } else { 1 });
    }

    // `--polter-host-write-project-fixture=<path>`: same reason and same shape
    // as the settings fixture above, for `project.rs`.
    if let Some(path) = host_flags().value("write-project-fixture") {
        let ok = project::write_fixture(path);
        std::process::exit(if ok { 0 } else { 1 });
    }

    let selftest = host_flags().has("selftest");
    // Stops the script once it has finished. **Not a tidiness fix.** Without
    // it the last step's "after" line reprints every tick forever, and then
    // "stuck on step N" and "finished step N and idle" look identical at the
    // tail of the log -- which is the one question this script exists to
    // answer. `--polter-host-striptest` says `striptest done`; this now does the same.
    let mut selftest_running = selftest;
    let script: &[(&str, &str)] = &[
        ("new_tab", "expect tab count 1 -> 2"),
        ("new_tab", "expect tab count 2 -> 3"),
        ("goto_tab:1", "expect active -> 1"),
        ("next_tab", "expect active -> 2"),
        ("move_tab:1", "expect active tab shifts right"),
        ("toggle_maximize", "expect IsZoomed false -> true"),
        ("toggle_maximize", "expect IsZoomed true -> false"),
        ("toggle_fullscreen", "expect style loses WS_OVERLAPPEDWINDOW"),
        ("toggle_fullscreen", "expect style restored"),
        ("copy_title_to_clipboard", "expect clipboard = active tab title"),
        // The read-only badge has no key of its own: the core ships no default
        // bind for `toggle_readonly` and it is not in the host accelerator
        // table either, so this script is the only way it gets exercised
        // without a hand-written config. Two steps, because "the badge came
        // up" and "the badge went away again" are different claims and the
        // second one is the one a stuck overlay would fail.
        ("toggle_readonly", "expect a [hud] readonly on line"),
        ("toggle_readonly", "expect a [hud] readonly off line"),
        ("close_tab:this", "expect tab count 3 -> 2"),
    ];
    let mut step = 0usize;
    if selftest {
        logf!("--polter-host-selftest: {} steps, one per second", script.len());
    }

    // After the frame exists, so the palette can centre on it, and after the
    // config exists, so it has commands to show.
    palette::init(hinst, config);
    // The quick terminal, and the global hotkey that reaches it when Polter
    // is not the foreground application. Created hidden; the hotkey is
    // registered on the frame, which is where WM_HOTKEY will arrive.
    quick::init(hinst, config, hwnd);
    search::init(hinst);
    keyseq::init(hinst);
    hud::init(hinst);
    taskbar::init(hinst);
    notify::init(hinst);
    divider::init(hinst);
    panedrag::init(hinst);
    highlight::init(hinst);
    settings_win::init(hinst);
    // **After the API is loaded**, because the provider asks it questions the
    // moment a menu is built.
    personas::install_core_provider();
    reload::init(hinst);
    // A config that failed to parse is the one thing worth interrupting a
    // start-up for: the terminal comes up looking normal and behaving like a
    // default install, with the reason only in a log nobody opened. The
    // errors used to be a box of their own; they are General › Advanced now
    // (settings.md §7.1), and the settings window opens there.
    general_ui::config_changed();

    start_watchdog();
    logf!("entering message loop; renderer thread drives redraw");

    // ---- loop ----
    //
    // Two things have to happen here that a plain PeekMessage loop does not do,
    // and neither of them fails visibly -- the symptom of missing either is
    // "the IME looks switched on but nothing composes", or a key dropped now
    // and then while typing:
    //
    //  1. Pump through `ITfMessagePump`, so TSF sees the queue.
    //  2. Offer WM_KEY* to `ITfKeystrokeMgr` first, and stop if it takes them.
    //
    // Falls back to the plain pump if TSF never came up, so a broken IME still
    // leaves a usable terminal.
    use windows::Win32::UI::TextServices::{ITfKeystrokeMgr, ITfMessagePump};
    let pump: Option<ITfMessagePump> =
        IME.with(|c| c.borrow().as_ref().and_then(|st| st.thread_mgr.cast().ok()));
    let keystrokes: Option<ITfKeystrokeMgr> =
        IME.with(|c| c.borrow().as_ref().and_then(|st| st.thread_mgr.cast().ok()));

    // `--polter-host-selfresize`: five seconds in, resize the frame once, from the host
    // itself, and log the centre pixel before and after.
    //
    // The open question is whether a resize *after* the context was built is
    // followed by the renderer -- the constraint in development.md 5.2 says
    // the window must already be its final size at `surface_new`, but not why.
    // If resizes are simply not followed, then dragging a window edge breaks
    // the terminal, which is a far worse defect than an init-time rule.
    //
    // Doing it from inside removes the two things that made this unmeasurable
    // by hand: mouse coordinates (two coordinate systems, one wrong click) and
    // a screenshot as the read-out. A black terminal after the resize shows up
    // here as `center_pixel` going to 0x000000, which is a number in a log.
    let selfresize = host_flags().has("selfresize");
    // The size before the resize, so the "after" step can work out which part
    // of the window is new. Kept here rather than re-measured because by then
    // the old size is gone.
    let mut resize_before: Option<(i32, i32)> = None;
    if selfresize {
        logf!("--polter-host-selfresize: the host will resize its own window once, at ~5s");
    }

    // See `modal_tick`.
    let modal_ticker = unsafe { SetTimer(None, 0, MODAL_TICK_MS, Some(modal_tick)) };
    // absence: means it was not reached -- the ticker started.
    if modal_ticker == 0 {
        // process-wide: one core, one main loop
        plogf!("[loop] the modal ticker did not start; a modal box will hold the core until it closes");
    }

    let mut msg = MSG::default();
    let mut ticks: u64 = 0;
    let mut pf_logged = false;
    'outer: loop {
        unsafe {
            loop {
                // **What was waiting before we asked** -- see `PUMP_SWALLOWED`.
                //
                // `ITfMessagePump::PeekMessageW` is called with `PM_REMOVE`, so
                // TSF takes the message off the queue and then decides whether
                // to hand it back. **A key it removes and does not return
                // leaves no trace anywhere**: `TestKeyDown` is never asked, so
                // there is no `TSF ate` line; nothing is dispatched, so there
                // is no `[key]` line. That is not a hypothetical -- a log with
                // 3,530 lines and `TSF ate` zero times still lost two
                // keydowns.
                //
                // `PM_NOREMOVE` only looks. It does not change which code the
                // key goes through, only whether we can see that it did.
                let mut waiting = MSG::default();
                let waiting_key = if PeekMessageW(
                    &mut waiting,
                    None,
                    WM_KEYFIRST,
                    WM_KEYLAST,
                    PM_NOREMOVE,
                )
                .as_bool()
                {
                    // **Only the parts of a key message that identify the
                    // key.** Two earlier versions of this got it wrong, and the
                    // way they were wrong is worth more than the fix.
                    //
                    // The first compared `time` as well; that was removed on
                    // the theory that a message passing through
                    // `ITfKeystrokeMgr` can come back with a different
                    // timestamp. **That theory was not wrong, it was
                    // incomplete** -- the identity still never matched, and the
                    // diagnostic below finally named the field:
                    //
                    // ```
                    // expected  lp=0x40310001
                    // returned  lp=0x00310001
                    // ```
                    //
                    // The difference is `0x40000000`, **bit 30 of lParam: the
                    // previous key state.** It describes the keyboard at the
                    // moment of observation, not the key -- so it can and does
                    // differ between two looks at the same message. Bit 31
                    // (transition state) is the same kind of thing.
                    //
                    // **Finding one field that really does vary is what stopped
                    // the search**, and there was a second one behind it. So
                    // this now keeps only what cannot drift: the message, the
                    // virtual key, and lParam's scan code (bits 16-23) with its
                    // extended flag (bit 24).
                    Some((
                        waiting.message,
                        waiting.wParam.0,
                        waiting.lParam.0 & KEY_IDENTITY_LPARAM,
                    ))
                } else {
                    None
                };

                // The screenshot overlay's keys are commands, not text: while
                // it is up (and its text box is not), TSF is not in the path
                // at all -- neither this pump nor the keystroke manager
                // below. See `shot::keys_are_raw`.
                let raw_keys = shot::keys_are_raw();
                let got = match pump.as_ref().filter(|_| !raw_keys) {
                    Some(p) => {
                        let mut ok = windows::core::BOOL(0);
                        p.PeekMessageW(
                            &mut msg,
                            HWND(std::ptr::null_mut()),
                            0,
                            0,
                            PM_REMOVE.0,
                            &mut ok,
                        )
                        .is_ok()
                            && ok.0 != 0
                    }
                    None => PeekMessageW(&mut msg, None, 0, 0, PM_REMOVE).as_bool(),
                };

                if let Some(id) = waiting_key {
                    PUMP_KEYS_SEEN.fetch_add(1, Ordering::Relaxed);
                    log_hkl_if_changed();
                    let returned = got
                        && (msg.message, msg.wParam.0, msg.lParam.0 & KEY_IDENTITY_LPARAM) == id;
                    if returned {
                        PUMP_KEYS_RETURNED.fetch_add(1, Ordering::Relaxed);
                    } else {
                        // Not returned. It may simply still be queued -- the
                        // pump is allowed to hand back something else first --
                        // so being gone is the part that means anything.
                        let mut after = MSG::default();
                        let still = PeekMessageW(
                            &mut after,
                            None,
                            WM_KEYFIRST,
                            WM_KEYLAST,
                            PM_NOREMOVE,
                        )
                        .as_bool()
                            && (
                                after.message,
                                after.wParam.0,
                                after.lParam.0 & KEY_IDENTITY_LPARAM,
                            ) == id;

                        // **Reported once, whichever branch we are in.**
                        //
                        // The first version only spoke when the pump had handed
                        // back a *key* message. It happened to fire -- and that
                        // was luck: had the pump returned something else, or
                        // nothing, it would have stayed silent and `returned=0`
                        // would have been an unexplained number all over again.
                        // **A diagnostic that only covers one branch has a
                        // silence that means several different things**, which
                        // is the fault it was added to remove.
                        if !MISMATCH_LOGGED.swap(true, Ordering::Relaxed) {
                            // process-wide: about the probe, not a window
                            plogf!(
                                "[key] pump probe: expected msg=0x{:x} wp=0x{:x} lp=0x{:x}; \
                                 got={} returned msg=0x{:x} wp=0x{:x} lp=0x{:x}; \
                                 still_queued={} (reported once. When got=false the returned \
                                 fields are stale and mean nothing.)",
                                id.0, id.1, id.2,
                                got,
                                msg.message, msg.wParam.0,
                                msg.lParam.0 & KEY_IDENTITY_LPARAM,
                                still
                            );
                        }

                        if !still {
                            let n = PUMP_SWALLOWED.fetch_add(1, Ordering::Relaxed) + 1;
                            if n <= SWALLOW_LOG_CAP {
                                // process-wide: the pump serves the thread
                                plogf!(
                                    "[key] pump swallowed msg=0x{:x} vk=0x{:02x} \
                                     (removed from the queue and never returned; \
                                     composing={:?} {} {})",
                                    id.0,
                                    id.1 as u16,
                                    composing_now(),
                                    imm_state(),
                                    crate::keys::binding_probe(
                                        id.0,
                                        WPARAM(id.1),
                                        LPARAM(id.2),
                                    )
                                );
                            }
                            if n == SWALLOW_LOG_CAP {
                                // process-wide: about the log, not a window
                                plogf!(
                                    "[key] pump swallowed: reached the {} line cap; further ones \
                                     are counted, not printed. The total is on the exit line.",
                                    SWALLOW_LOG_CAP
                                );
                            }
                        }
                    }
                }

                if !got {
                    break;
                }
                if msg.message == WM_QUIT {
                    break 'outer;
                }

                // **The first key while a terminal is lit ends it and goes
                // nowhere** (task 1690) -- asked before TSF, which would
                // otherwise have the key first.
                if highlight::pre_translate(&msg) {
                    continue;
                }

                // **Chords that are ours are not offered to TSF at all.**
                //
                // While an input method composes, TSF claims keys before the
                // core is ever asked -- a real machine showed `ctrl`, `shift`
                // and `c` all taken with `composing=Some(true)`, so every
                // application shortcut was dead for as long as a candidate
                // window was open. This is the one point where that can be
                // changed: `TestKeyDown` is the earliest we are consulted, and
                // a key TSF takes never reaches a window procedure at all.
                //
                // # Only `performable=no`, and that is not a safety margin
                //
                // We ask the core here, and the core will decide again after
                // dispatch. Two evaluations, and state could differ between
                // them -- **except for exactly the class we intercept**: a
                // binding that is *not* `performable` does not depend on
                // terminal state, which is what "not performable" means. So
                // the one kind of key we take away is the one kind whose two
                // answers cannot disagree. **The risk is not mitigated here,
                // it is absent.**
                //
                // Intercepting a `performable` binding would be the opposite:
                // the core would decline it after we had already taken it from
                // the input method, the host accelerator table would decline
                // it too, and the key would be handled by nobody -- **worse
                // than today, where at least the IME uses it.**
                //
                // # What this changes outside composition, and when that stops
                //   being harmless
                //
                // This is not conditional on composing -- deliberately: the
                // `composing` flag is unreliable for the first key of a
                // composition, and it is not needed, because that first key is
                // a bare letter and answers `binding=no` anyway. **One less
                // piece of state is one less thing to be wrong.**
                //
                // The consequence is that input methods now never see any
                // chord we bind non-performably, composing or not. **Today
                // that costs nothing**, because nothing in our table is a
                // chord an IME wants: `ctrl+space` (IME on/off), `ctrl+.`
                // (punctuation width) and `ctrl+shift` (layout switch) are all
                // unbound by us.
                //
                // **That is a sentence about today.** The day somebody binds
                // one of them -- and we added eight bindings in a single
                // afternoon -- this line takes it away from the input method
                // silently: no error, no log, the key simply stops doing what
                // the IME user expects. Check that list before adding a chord
                // with `ctrl` and no `shift`.
                let ours = crate::keys::ask_binding(msg.message, msg.wParam, msg.lParam);
                if ours.may_intercept() {
                    // Trace only the first few, and only these: the question
                    // is where one interception loses a composition, not what
                    // every key does.
                    let t = TRACED.fetch_add(1, Ordering::Relaxed) + 1;
                    TRACING_INTERCEPT.store(t <= 10, Ordering::Release);
                    let n = INTERCEPTED.fetch_add(1, Ordering::Relaxed) + 1;
                    if n <= 40 {
                        // process-wide: the pump serves the thread, and this
                        // says what the pump did with a message
                        plogf!(
                            "[key] kept from TSF msg=0x{:x} vk=0x{:02x} composing={:?} \
                             ({})",
                            msg.message,
                            msg.wParam.0 as u16,
                            composing_now(),
                            ours.label()
                        );
                    }
                    if n == 40 {
                        // process-wide: about the log, not a window
                        plogf!(
                            "[key] kept from TSF: reached the 40 line cap; further ones are \
                             counted, not printed. The total is on the exit line."
                        );
                    }
                }

                // Not offered to TSF when it is ours: it falls through to
                // `TranslateMessage` + `DispatchMessageW` below, exactly as if
                // TSF had been asked and had declined.
                let mut eaten = false;
                if let Some(k) = &keystrokes.as_ref().filter(|_| !ours.may_intercept() && !raw_keys) {
                    match msg.message {
                        WM_KEYDOWN | WM_SYSKEYDOWN => {
                            if k.TestKeyDown(msg.wParam, msg.lParam)
                                .map(|b| b.as_bool())
                                .unwrap_or(false)
                            {
                                eaten = k
                                    .KeyDown(msg.wParam, msg.lParam)
                                    .map(|b| b.as_bool())
                                    .unwrap_or(false);
                            }
                        }
                        WM_KEYUP | WM_SYSKEYUP => {
                            if k.TestKeyUp(msg.wParam, msg.lParam)
                                .map(|b| b.as_bool())
                                .unwrap_or(false)
                            {
                                eaten = k
                                    .KeyUp(msg.wParam, msg.lParam)
                                    .map(|b| b.as_bool())
                                    .unwrap_or(false);
                            }
                        }
                        _ => {}
                    }
                }
                // A key TSF takes is never dispatched, so the surface window
                // never sees it and `keys.rs` cannot log it. This is the only
                // place that can tell "the core declined the key" apart from
                // "the core was never offered the key", and those two have the
                // same symptom: nothing happens.
                if eaten {
                    let n = TSF_ATE.fetch_add(1, Ordering::Relaxed) + 1;
                    if n <= 40 {
                        logf!(
                            "[key] TSF ate msg=0x{:x} vk=0x{:02x} composing={:?} {} \
                             (not dispatched)",
                            msg.message,
                            msg.wParam.0 as u16,
                            composing_now(),
                            // **The same answer the decision used**, not a
                            // second call: two calls could disagree, and a log
                            // line that disagrees with the branch it is
                            // describing is worse than no line.
                            ours.label()
                        );
                    }
                    // **Say when the cap is reached.** Without this the line
                    // stops appearing and "no more were eaten" and "we stopped
                    // writing them down" become the same reading -- which is
                    // how a count of forty came to look like a count of forty
                    // events rather than a saturated counter.
                    if n == 40 {
                        // process-wide: about the log, not a window
                        plogf!(
                            "[key] TSF ate: reached the 40 line cap; further ones are counted, \
                             not printed. The total is on the exit line."
                        );
                    }
                } else if panedrag::pre_translate(&msg) {
                    // Esc while a pane or a tab is being dragged: the drag is
                    // put back, and the key goes nowhere (task 1549).
                } else if settings_win::pre_translate(&msg) {
                    // The settings window's own chord, taken before any of its
                    // controls could swallow it (task 1005).
                } else {
                    trace_intercept("before TranslateMessage");
                    let _ = TranslateMessage(&msg);
                    trace_intercept("after TranslateMessage / before DispatchMessageW");
                    DispatchMessageW(&msg);
                    trace_intercept("after DispatchMessageW");
                }
                TRACING_INTERCEPT.store(false, Ordering::Release);
            }
            tick_core(api_box, app);
        }
        ticks += 1;
        TICKS.store(ticks, Ordering::Relaxed);

        // **Every window's queue, every tick, whether or not the hook is on.**
        //
        // `WM_POLTER_OP` still wakes the target window the moment something is
        // queued, so nothing here changes when an op runs in an ordinary run.
        // What it adds is a second driver that does not depend on a posted
        // message arriving -- which is what a held-back op needs, because the
        // message that would have run it has already been dispatched and
        // consumed.
        //
        // **Deliberately not gated on `ops_delay_ms() > 0`.** Gating it would
        // mean the hook changes which code drives the queue, and an
        // instrument that changes the path is measuring a different program
        // from the one that ships. This way the driver is the same in both
        // cases and the hook's whole effect is one comparison against a
        // timestamp.
        for w in winid::all() {
            tabs::run_ops(w, app, hinst);
        }

        // One self-test step per ~1.2s, starting after 2s so the first
        // surface has settled.
        if selftest_running && ticks > 250 && ticks % 150 == 0 && step < script.len() {
            let (act, expect) = script[step];
            step += 1;
            let zoomed = unsafe { IsZoomed(hwnd).as_bool() };
            let style = unsafe { GetWindowLongPtrW(hwnd, GWL_STYLE) } as u32;
            logf!(
                "[selftest {}/{}] {:?} -- {}  (before: tabs={} active={} zoomed={} style=0x{:x})",
                step,
                script.len(),
                act,
                expect,
                tabs::count(hwnd),
                tabs::active_index(hwnd) + 1,
                zoomed,
                style
            );
            let ok = binding(act);
            logf!(
                "[selftest {}/{}] binding_action returned {}",
                step,
                script.len(),
                ok
            );
        }
        // The state *after* the queued op has run, one second later.
        if selftest_running && ticks > 250 && ticks % 150 == 75 && step > 0 {
            let zoomed = unsafe { IsZoomed(hwnd).as_bool() };
            let style = unsafe { GetWindowLongPtrW(hwnd, GWL_STYLE) } as u32;
            logf!(
                "[selftest {}/{}] after: tabs={} active={} zoomed={} style=0x{:x}",
                step,
                script.len(),
                tabs::count(hwnd),
                tabs::active_index(hwnd) + 1,
                zoomed,
                style
            );
            if step == script.len() {
                logf!("[selftest] selftest done -- {} steps executed", step);
                selftest_running = false;
            }
        }

        if selfresize && ticks == 625 {
            let sw = tabs::active_hwnd(hwnd);
            let mut rc = RECT::default();
            unsafe {
                let _ = GetClientRect(sw, &mut rc);
            }
            resize_before = Some((rc.right - rc.left, rc.bottom - rc.top));
            wlogf!(hwnd, 
                "[resize] before: surface client {}x{} center_pixel=0x{:06x}",
                rc.right - rc.left,
                rc.bottom - rc.top,
                center_pixel(sw)
            );
            unsafe {
                let _ = SetWindowPos(hwnd, None, 0, 0, 1240, 820, SWP_NOMOVE | SWP_NOZORDER);
            }
            wlogf!(hwnd, "[resize] frame SetWindowPos -> 1240x820 issued");
        }
        if selfresize && ticks == 750 {
            let sw = tabs::active_hwnd(hwnd);
            let mut rc = RECT::default();
            unsafe {
                let _ = GetClientRect(sw, &mut rc);
            }
            let new = (rc.right - rc.left, rc.bottom - rc.top);
            wlogf!(hwnd, 
                "[resize] after: surface client {}x{} center_pixel=0x{:06x}",
                new.0,
                new.1,
                center_pixel(sw)
            );

            // **The criterion.** The centre above says whether the window went
            // black; this says whether anything was drawn at the new size at
            // all, which is the thing the centre cannot see.
            match resize_before.and_then(|old| newly_exposed_point(old, new).map(|p| (old, p))) {
                Some((old, (px, py))) => {
                    let c = pixel_at(sw, px, py);
                    wlogf!(hwnd, 
                        "[resize] new-region pixel at ({},{}) = 0x{:06x}  (was outside {}x{}; \
                         0x000000 means nothing was drawn there)",
                        px,
                        py,
                        c,
                        old.0,
                        old.1
                    );
                }
                None => wlogf!(
                    hwnd,
                    "[resize] nothing grew ({:?} -> {:?}); the new-region criterion does not apply",
                    resize_before,
                    new
                ),
            }
        }

        // One striptest step per ~0.6s, starting after 2s so the first
        // surface has settled. Slow enough that each step's messages are
        // pumped before the next one runs -- which matters, because the
        // question being asked is whether a repaint happened.
        if qt_running && ticks > 250 && ticks % 100 == 0 {
            let hinst: HINSTANCE = unsafe { GetModuleHandleW(None).unwrap().into() };
            qt_running = quick::script_step(app, hinst, qt_step);
            qt_step += 1;
        }

        if strip_running && ticks > 250 && ticks % 75 == 0 {
            strip_running = strip::script_step(hwnd, strip_step);
            strip_step += 1;
        }

        // ~1s at 8ms/iteration. This is the *main thread's* pulse: if a
        // nested modal loop (window move/size) blocks the pump, these lines
        // stop appearing, which is exactly the condition we want to observe.
        // Twice a second: often enough that a kill a moment after a drag still
        // has the new position, rare enough that dragging a window is not a
        // write per frame.
        if ticks % 62 == 0 {
            session::flush_if_dirty(hwnd);
        }

        // absence: means it was not reached -- `ticks` counts iterations of
        // this loop and nothing else, so the line stops exactly when the loop
        // does. ⚠️ The resolution is one line per 125 iterations: a stall
        // shorter than that fits between two healthy-looking lines, and a
        // line having appeared once is not the loop still running. The
        // reading is whether the number is still growing.
        if ticks % 125 == 0 {
            let sw = tabs::active_hwnd(hwnd);
            let pf = pixel_format_of(sw);
            if pf > 0 && !pf_logged {
                pf_logged = true;
                log_pixel_format(sw, pf);
            }
            logf!(
                "[loop] pid={} main-thread alive, ticks={} main_thread_paints={} \
                 surface_pixel_format={} center_pixel=0x{:06x}",
                unsafe { windows::Win32::System::Threading::GetCurrentProcessId() },
                ticks,
                PAINTS.load(Ordering::Relaxed),
                pf,
                center_pixel(sw)
            );
        }
        // ---- P-1: every window's state line, at a moment the tester picks
        //
        // **A file, not a hotkey and not a timer.** A timer prints each
        // window's line whenever that window happens to change, and comparing
        // two such lines is comparing two different moments -- which is the
        // one thing this reading must not do, since the question is whether
        // one window moved while the other did not. A hotkey would go through
        // the key path, and the key path is where this port's injector is
        // blind. A sentinel file is a trigger the tester holds: write it, and
        // the next tick prints one line per window and deletes it.
        if ticks % 12 == 0 {
            if let Some(mark) = dumpstate_path() {
                if mark.exists() {
                    let _ = std::fs::remove_file(&mark);
                    let wins = winid::all();
                    // process-wide: the dump spans every window, so it belongs
                    // to none of them; the per-window lines follow it
                    plogf!("[dump] state of {} window(s), taken at one instant", wins.len());
                    for w in wins {
                        strip::log_state(w, "dump");
                    }
                }
            }
        }

        std::thread::sleep(std::time::Duration::from_millis(8));
    }

    // ---- P-3: what leaving actually did, once, and only when leaving
    //
    // **Printed after the message loop, which is the only place that means
    // "really exiting".** A line printed next to `PostQuitMessage` would be
    // printed by every path that asks to quit, including a close the person
    // then declines.
    //
    // **The tab count cannot be read here (task 3242).** By the time the loop
    // ends the window that ended the process has been destroyed, and on the
    // window-X route its tabs were closed before even that -- so
    // `tabs::count(hwnd)` here answered 0 on every run. The number is
    // recorded by the steps that take a window away, while the tabs are still
    // there; see `exit_tabs`.
    let open_tabs = exit_tabs::AT_EXIT.count();
    session::flush_if_dirty(hwnd);
    core_quitting("the main loop ended");
    // process-wide: the process is leaving; the count is about the window
    // that went last, because by now no window is left for the line to be
    // about
    plogf!(
        "[main] exiting: session flushed, {} tabs were open when the last window went",
        open_tabs
    );
    // **The counters, so an absence becomes a reading.**
    //
    // `swallowed=0` means nothing on its own -- it is also what a probe that
    // never ran prints. Next to `seen`, it says how many key messages went
    // past while the probe was watching, and only then is the zero worth
    // something.
    //
    let (seen, returned, swallowed) = (
        PUMP_KEYS_SEEN.load(Ordering::Relaxed),
        PUMP_KEYS_RETURNED.load(Ordering::Relaxed),
        PUMP_SWALLOWED.load(Ordering::Relaxed),
    );
    // process-wide: totals for the process
    plogf!(
        "[key] pump totals: seen={} returned={} swallowed={} tsf_ate={} kept_from_tsf={}",
        seen,
        returned,
        swallowed,
        TSF_ATE.load(Ordering::Relaxed),
        INTERCEPTED.load(Ordering::Relaxed)
    );
    // **The floor for the counter above, and it exists because the first
    // version shipped without one.** That version recorded all seventeen key
    // messages of a run as "swallowed" -- the identity check never matched
    // once -- and the numbers looked like a discovery rather than a broken
    // probe. `seen` is what gave it away, by being exactly equal to
    // `swallowed`.
    //
    // **A probe that cannot report its own failure hands you seventeen
    // findings instead of one fault**, so this says it plainly: in any run
    // where keys were pressed at all, some of them must have come back.
    if seen > 0 && returned == 0 {
        // process-wide: about the probe, not a window
        plogf!(
            "[key] pump probe is BROKEN: {} key message(s) went past and not one was \
             recognised coming back, so `swallowed={}` counts nothing but the check \
             failing. Do not read it as evidence of lost keys.",
            seen,
            swallowed
        );
    }
}


#[cfg(test)]
mod wd_tests {
    use super::*;

    /// **The buffer and the line it must hold, connected.**
    ///
    /// The two numbers used to sit apart -- a 256-byte buffer and a line that
    /// happened to be about 234 bytes -- with nothing between them but the
    /// arithmetic somebody did once. This builds the line with every number at
    /// its widest, so a new field, or a longer phrase, fails here instead of
    /// quietly losing the end of the alarm.
    #[test]
    fn alarm_line_fits() {
        let l = blocked_line(
            u64::MAX,
            u64::MAX,
            u64::MAX,
            u64::MAX,
            u64::MAX,
            u64::MAX,
            u64::MAX,
        );
        assert!(
            !l.truncated,
            "the alarm line no longer fits in Line::CAP ({} bytes); it needs {}+",
            Line::CAP,
            l.n
        );
    }

    /// The flag is not decorative: prove it turns on.
    #[test]
    fn truncation_is_reported() {
        let mut l = Line::new();
        for _ in 0..Line::CAP + 1 {
            l.s("x");
        }
        assert!(l.truncated);
    }

    /// **The notice has to end up in the bytes that get written.**
    ///
    /// The previous version appended it, and appending to a full buffer is a
    /// no-op -- so the one line that needed to say it had been cut said
    /// nothing, and lost its newline into the bargain. `alarm` writes
    /// `b[..n]`, so that is what this reads.
    #[test]
    fn a_cut_line_says_so_in_what_gets_written() {
        let mut l = Line::new();
        for _ in 0..Line::CAP + 50 {
            l.s("x");
        }
        assert!(l.truncated);
        l.mark_truncated();
        let written = String::from_utf8_lossy(&l.b[..l.n]).to_string();
        assert!(
            written.ends_with("[TRUNCATED]\n"),
            "the written bytes must end with the notice and a newline, not run \
             into the next line; they end with {:?}",
            &written[written.len().saturating_sub(20)..]
        );
    }
}

#[cfg(test)]
mod pairing_tests {
    use super::{core_commit, same_commit};

    /// The shape the core actually reports: a semantic version whose build
    /// metadata is the abbreviated commit.
    #[test]
    fn the_commit_comes_out_of_a_real_version_string() {
        assert_eq!(core_commit("1.3.2-HEAD-+1fe09f51b"), Some("1fe09f51b"));
        assert_eq!(core_commit("0.1.71-feature/v0.4+abc1234"), Some("abc1234"));
    }

    /// **Every way of failing to parse lands on `None`, and `None` is neither
    /// answer.**
    ///
    /// This is the rule the whole check turns on. The host's own commit is
    /// compiled in and never parsed, so a parse failure here cannot produce a
    /// false *match* -- it produces a false *mismatch*, which is worse in the
    /// way that matters: an alarm on a correctly matched pair is believed
    /// once and skipped forever after, and this line is worth something only
    /// while it is still read.
    #[test]
    fn anything_unparseable_is_unknown_rather_than_wrong() {
        for v in [
            "",                       // the core said nothing
            "1.3.2",                  // no build metadata at all
            "1.3.2-HEAD-+",           // a `+` with nothing after it
            "1.3.2-HEAD-+zzzz",       // not hexadecimal
            "1.3.2-HEAD-+ab",         // too short to mean anything
            "1.3.2+0123456789abcdef0123456789abcdef012345678", // too long to be a hash
            "some entirely new format the core grew later",
        ] {
            assert_eq!(core_commit(v), None, "{v:?} must be unknown, not a verdict");
        }
    }

    /// The core's own "git could not tell me" fallback is a real-looking hex
    /// string. **Two fallbacks comparing equal would manufacture a match out
    /// of two absences**, so it has to be refused by name.
    #[test]
    fn the_cores_unknown_fallback_is_not_a_commit() {
        assert_eq!(core_commit("1.3.2-HEAD-+0000000"), None);
    }

    /// Both sides abbreviate with git's own rule, which lengthens as a
    /// repository grows. **A length difference is not a mismatch**, and
    /// treating it as one would raise an alarm on a matched pair.
    #[test]
    fn a_shorter_abbreviation_of_the_same_commit_still_matches() {
        assert!(same_commit("1fe09f51b", "1fe09f5"));
        assert!(same_commit("1fe09f5", "1fe09f51b"));
        assert!(same_commit("ABC1234", "abc1234"), "hex case must not matter");
    }

    /// **The floor for the test above.** If `same_commit` answered `true` for
    /// everything -- which is what a too-eager prefix rule does -- the
    /// previous test would pass and the check would never fire again.
    #[test]
    fn different_commits_do_not_match() {
        assert!(!same_commit("1fe09f51b", "2fe09f51b"));
        assert!(!same_commit("abc1234", "abc1235"));
        // Too little in common to be an abbreviation of anything.
        assert!(!same_commit("ab", "abc1234"), "a stub must not match by prefix");
        assert!(!same_commit("", "abc1234"));
    }
}

#[cfg(test)]
mod core_sink_note_tests {
    use super::core_sink_note;

    /// ⚠️ **The defect, stated as a test.** A colliding handle points at the
    /// log file; failing to re-point it leaves it pointing there. So the one
    /// thing this note may never say, in any wording, is that nothing reaches
    /// the log -- 193 core records reached it in the run that said so.
    #[test]
    fn a_collision_is_never_reported_as_silence() {
        for (m, c) in [(0usize, 1usize), (1, 1), (0, 3)] {
            let s = core_sink_note(m, c).to_ascii_lowercase();
            assert!(
                s.contains("still point at this log file"),
                "missing={m} colliding={c}: a collided stream still reaches the log, and the \
                 note must say so; got: {s}"
            );
            // ⚠️ Spelled in halves on purpose: the checker beside this
            // (`the-stdio-verdict-reads-its-classification.py`) reads this
            // file as text, and a test that writes the banned wording out in
            // full is indistinguishable to it from the defect coming back.
            assert!(
                !s.contains(concat!("no ", "sink")),
                "missing={m} colliding={c}: got: {s}"
            );
        }
    }

    /// The other half must stay sayable: streams Windows never gave us, that
    /// this run could not point anywhere, really are lost.
    #[test]
    fn missing_alone_is_reported_as_lost() {
        let s = core_sink_note(2, 0);
        assert!(s.contains("lost this run"), "{s}");
        assert!(!s.contains("still point at this log file"), "{s}");
    }

    /// Three different situations, three different sentences -- a note that
    /// reads the same either way is a note that was not read from anything.
    #[test]
    fn the_three_cases_do_not_share_a_sentence() {
        let a = core_sink_note(1, 0);
        let b = core_sink_note(0, 1);
        let c = core_sink_note(1, 1);
        assert_ne!(a, b);
        assert_ne!(a, c);
        assert_ne!(b, c);
    }
}
