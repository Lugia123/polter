use super::*;

fn leaf(cwd: &str) -> SavedNode {
    SavedNode::Leaf(SavedLeaf::plain(cwd, Agent::None))
}

fn one_tab(name: &str, root: SavedNode) -> Snapshot {
    Snapshot {
        name: name.to_string(),
        saved_at: 1,
        group: None,
        color: PaneColor::None,
        windows: vec![Window { frame: None, front: 0, tabs: vec![Tab::unnamed(root)] }],
        next_scrollback: None, opened_by_supervisor: Vec::new(),
    }
}

// ---------------------------------------------------------------------------
// The shared files
// ---------------------------------------------------------------------------

/// Every file in `test/project-format/`, by name, as the build found it
/// (`build.rs`): embedded, so the test binary needs no source tree beside it.
const SHARED: &[(&str, &[u8])] = include!(concat!(env!("OUT_DIR"), "/project_format_files.rs"));

/// **The files `src/Project.zig` makes, read here and written back.**
///
/// `index.txt` says what each is: `same` (read and written, it is the same
/// bytes), `from` (`<stem>.in.json` read and written is the bytes of
/// `<stem>.json`), `refused` (`<stem>.in.json` is from a later format and
/// must not be read), `damaged` (`<stem>.in.json` says what the format does
/// not allow and must not be read). Nothing in this crate makes any of them, so a writer
/// here that drops a field, orders two keys the other way or prints a number
/// its own way is a red line that shows both byte strings -- not a file that
/// went out and came back the same.
///
/// A round trip alone would not say that: this build reading and writing its
/// own mistake back is green.
#[test]
fn every_shared_file_is_read_and_written_back_as_the_same_bytes() {
    let read = |name: String| -> Vec<u8> {
        SHARED.iter().find(|(n, _)| *n == name).map(|(_, b)| b.to_vec()).unwrap_or_else(|| panic!("{name}: not in test/project-format"))
    };
    let index = String::from_utf8(read("index.txt".to_string())).expect("test/project-format/index.txt");

    let (mut rows, mut named) = (0, 0);
    for line in index.lines().filter(|l| !l.is_empty()) {
        let (kind, stem) = line.split_once('\t').unwrap_or_else(|| panic!("index.txt: {line:?} is not `kind<TAB>stem`"));
        rows += 1;
        match kind {
            "same" => {
                named += 1;
                let want = read(format!("{stem}.json"));
                let got = emit(&parse_snapshot(&want).unwrap_or_else(|e| panic!("{stem}.json: {e:?}"))).unwrap();
                assert_eq!(got, String::from_utf8(want).unwrap(), "{stem}.json did not come back as it went in");
            }
            "from" => {
                named += 2;
                let want = read(format!("{stem}.json"));
                let input = read(format!("{stem}.in.json"));
                let got = emit(&parse_snapshot(&input).unwrap_or_else(|e| panic!("{stem}.in.json: {e:?}"))).unwrap();
                assert_eq!(got, String::from_utf8(want.clone()).unwrap(), "{stem}.in.json was not written as {stem}.json");
                // What it was written as reads, and stays as it is.
                let again = emit(&parse_snapshot(&want).unwrap_or_else(|e| panic!("{stem}.json: {e:?}"))).unwrap();
                assert_eq!(again, String::from_utf8(want).unwrap(), "{stem}.json did not come back as it went in");
            }
            "refused" => {
                named += 1;
                let input = read(format!("{stem}.in.json"));
                assert!(
                    matches!(parse_snapshot(&input), Err(ReadError::TooNew { .. })),
                    "{stem}.in.json must be refused as too new, and read as {:?}",
                    parse_snapshot(&input)
                );
            }
            "damaged" => {
                named += 1;
                let input = read(format!("{stem}.in.json"));
                assert!(
                    matches!(parse_snapshot(&input), Err(ReadError::Corrupt)),
                    "{stem}.in.json must be refused as damaged, and read as {:?}",
                    parse_snapshot(&input)
                );
            }
            other => panic!("index.txt: unknown kind {other:?}"),
        }
    }

    // A reader that found nothing passed every row it found.
    assert!(rows >= 11, "index.txt has {rows} rows; there were 11 when this was written");
    // And no file here that the index does not name.
    let on_disk = SHARED.iter().filter(|(n, _)| n.ends_with(".json")).count();
    assert_eq!(on_disk, named, "test/project-format has a .json file index.txt does not name, or names one that is not there");
}

/// The rules for a string and a number, said here as well as in the shared
/// files so that a failure names the rule.
#[test]
fn a_string_and_a_number_are_written_one_way() {
    let mut s = String::new();
    string(&mut s, "a/b \"q\" \\ \t\n\u{1}\u{1f}\u{7f} 写 🧪 \u{2028}");
    assert_eq!(s, "\"a/b \\\"q\\\" \\\\ \\u0009\\u000a\\u0001\\u001f\u{7f} 写 🧪 \u{2028}\"");

    for (value, want) in [
        (0.62, "0.62"),
        (1.0, "1"),
        (0.0, "0"),
        (0.1 + 0.2, "0.30000000000000004"),
        (1e-7, "0.0000001"),
        (1e21, "1000000000000000000000"),
        (-1920.0, "-1920"),
        (123456789.125, "123456789.125"),
    ] {
        let mut s = String::new();
        number(&mut s, value).unwrap();
        assert_eq!(s, want);
    }
    for bad in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
        assert_eq!(number(&mut String::new(), bad), Err(EmitError::NotFinite));
        let root = SavedNode::Split { axis: Axis::Horizontal, ratio: bad, left: Box::new(leaf("/a")), right: Box::new(leaf("/b")) };
        assert_eq!(emit(&one_tab("n", root)), Err(EmitError::NotFinite));
    }
}

/// A stack is at least two panes with one of them showing -- to write as to
/// read. One terminal in a pane is a `Leaf`, and it is not the writer that
/// turns a stack of one into it.
#[test]
fn a_stack_is_at_least_two_panes_with_one_of_them_showing() {
    let pane = || SavedLeaf::plain("", Agent::None);
    for (shown, members) in [(0, vec![pane()]), (0, vec![]), (2, vec![pane(), pane()])] {
        assert_eq!(emit(&one_tab("n", SavedNode::Stack { shown, members })), Err(EmitError::BadStack));
    }
    // Format 1 has no such node: a file that old with one in it is damaged.
    let old = br#"{"name":"old","saved_at":1,"root":{"kind":"stack","shown":0,
        "members":[{"kind":"leaf","cwd":"/a"},{"kind":"leaf","cwd":"/b"}]}}"#;
    assert_eq!(parse_snapshot(old), Err(ReadError::Corrupt));

    // Its members are panes like any other: counted, named, walked in order.
    let named = |cwd: &str, snap: &str| SavedLeaf { scrollback: snap.to_string(), ..SavedLeaf::plain(cwd, Agent::None) };
    let stack = SavedNode::Stack { shown: 1, members: vec![named("/a", "0.snap"), named("/b", "3.snap")] };
    let p = one_tab("p", SavedNode::Split { axis: Axis::Horizontal, ratio: 0.5, left: Box::new(stack), right: Box::new(leaf("/c")) });
    assert_eq!(p.pane_count(), 3);
    assert_eq!(p.scrollback_names(), ["0.snap", "3.snap"]);
    // And to the layout a stack is one pane: who is in it is not layout.
    use polter_settings_shell::projects::Shape;
    assert!(matches!(to_shape(p.tabs().next().unwrap()), Shape::Split { first, .. } if *first == Shape::Pane));
}

// ---------------------------------------------------------------------------
// The two formats
// ---------------------------------------------------------------------------

#[test]
fn a_format_1_file_reads_as_one_window_with_one_tab_and_nobody_knows_who_was_in_its_panes() {
    let bytes = br#"{"name":"old","saved_at":7,"next_scrollback":2,"group":"not a format 1 key",
        "root":{"kind":"leaf","cwd":"/a","scrollback":"1.snap","agent":{"kind":"agent","supervisor":true}}}"#;
    let snap = parse_snapshot(bytes).unwrap();
    assert_eq!(
        snap,
        Snapshot {
            name: "old".to_string(),
            saved_at: 7,
            group: None,
            color: PaneColor::None,
            windows: vec![Window {
                frame: None,
                front: 0,
                tabs: vec![Tab {
                    title: None,
                    root: SavedNode::Leaf(SavedLeaf {
                        cwd: "/a".to_string(),
                        title: String::new(),
                        title_chosen: false,
                        history: String::new(),
                        scrollback: "1.snap".to_string(),
                        by_supervisor: false,
                        // Nobody's seat: the agent the stray key describes
                        // is not read, so neither is its being the supervisor.
                        supervisor_seat: Some(false),
                        color: Some(PaneColor::None),
                        workers: Some(Workers::Allowed),
                        shielded: Some(false),
                        // Not `None`, and not the agent the stray key describes.
                        agent: Agent::Unknown,
                    })
                }],
            }],
            next_scrollback: Some(2), opened_by_supervisor: Vec::new(),
        }
    );
    assert_eq!(format_of(bytes), Ok(1));

    // No `root` is a project with nothing in it, not a corrupt one.
    let blank = parse_snapshot(br#"{"name":"blank","saved_at":1}"#).unwrap();
    assert!(blank.windows.is_empty());
    assert!(blank.tabs().next().is_none());
}

#[test]
fn a_file_from_a_later_format_is_refused_as_too_new_and_is_never_read_as_format_1() {
    // It has everything a format 1 file has. Read as one, it is a project of
    // one pane, and the next save writes that over whatever it was.
    // One past this build, whatever this build is: the test was written
    // with 3 and went stale when 3 became the format written.
    let n = FORMAT_VERSION + 1;
    let later = format!(r#"{{"format":{n},"name":"later","saved_at":1,"root":{{"kind":"leaf","cwd":"/a"}}}}"#);
    let later = later.as_bytes();
    assert_eq!(parse_snapshot(later), Err(ReadError::TooNew { found: n }));
    assert_eq!(format_of(later), Err(ReadError::TooNew { found: n }));
    assert!(ReadError::TooNew { found: n }.to_string().contains(&format!("format {n}")));

    // A `format` that is not a version at all is a damaged file.
    for bad in ["0", "-1", "\"2\"", "2.0", "null", "true", "[2]", "18446744073709551615"] {
        let bytes = format!(r#"{{"format":{bad},"name":"n","saved_at":1,"windows":[]}}"#);
        assert_eq!(parse_snapshot(bytes.as_bytes()), Err(ReadError::Corrupt), "format {bad}");
    }

    // And `format: 1` said out loud is format 1.
    let one = parse_snapshot(br#"{"format":1,"name":"n","saved_at":1,"root":{"kind":"leaf"}}"#).unwrap();
    assert_eq!(one.windows.len(), 1);
}

#[test]
fn a_format_2_file_that_lacks_what_format_2_always_writes_is_corrupt() {
    let leaf = r#"{"kind":"leaf","agent":{"kind":"none"}}"#;
    let cases = [
        ("no tabs key", r#"[{"front":0}]"#.to_string()),
        ("a window with no tab", r#"[{"front":0,"tabs":[]}]"#.to_string()),
        ("no front", format!(r#"[{{"tabs":[{{"root":{leaf}}}]}}]"#)),
        ("front past the last tab", format!(r#"[{{"front":1,"tabs":[{{"root":{leaf}}}]}}]"#)),
        ("front below zero", format!(r#"[{{"front":-1,"tabs":[{{"root":{leaf}}}]}}]"#)),
        ("a tab with no root", r#"[{"front":0,"tabs":[{}]}]"#.to_string()),
        ("a leaf that does not say who", r#"[{"front":0,"tabs":[{"root":{"kind":"leaf"}}]}]"#.to_string()),
        ("an agent of no kind this build names", r#"[{"front":0,"tabs":[{"root":{"kind":"leaf","agent":{"kind":"robot"}}}]}]"#.to_string()),
        ("an agent that does not say whether it supervises", r#"[{"front":0,"tabs":[{"root":{"kind":"leaf","agent":{"kind":"agent"}}}]}]"#.to_string()),
        ("an agent whose role is not text", r#"[{"front":0,"tabs":[{"root":{"kind":"leaf","agent":{"kind":"agent","role":1,"supervisor":false}}}]}]"#.to_string()),
        ("a stack of one", format!(r#"[{{"front":0,"tabs":[{{"root":{{"kind":"stack","shown":0,"members":[{leaf}]}}}}]}}]"#)),
        ("a stack of none", r#"[{"front":0,"tabs":[{"root":{"kind":"stack","shown":0,"members":[]}}]}]"#.to_string()),
        ("a stack showing a member it has not", format!(r#"[{{"front":0,"tabs":[{{"root":{{"kind":"stack","shown":2,"members":[{leaf},{leaf}]}}}}]}}]"#)),
        ("a stack showing a member below zero", format!(r#"[{{"front":0,"tabs":[{{"root":{{"kind":"stack","shown":-1,"members":[{leaf},{leaf}]}}}}]}}]"#)),
        ("a stack that does not say which shows", format!(r#"[{{"front":0,"tabs":[{{"root":{{"kind":"stack","members":[{leaf},{leaf}]}}}}]}}]"#)),
        ("a stack with no members key", r#"[{"front":0,"tabs":[{"root":{"kind":"stack","shown":0}}]}]"#.to_string()),
        ("a stack with a split in it", format!(r#"[{{"front":0,"tabs":[{{"root":{{"kind":"stack","shown":0,"members":[{leaf},{{"kind":"split","direction":"horizontal","ratio":0.5,"left":{leaf},"right":{leaf}}}]}}}}]}}]"#)),
        // Everything a leaf needs, under another kind: it is the kind that is
        // refused, not something that happens to be missing.
        ("a stack with a member that says it is a split", format!(r#"[{{"front":0,"tabs":[{{"root":{{"kind":"stack","shown":0,"members":[{leaf},{{"kind":"split","agent":{{"kind":"none"}}}}]}}}}]}}]"#)),
        ("a stack with a stack in it", format!(r#"[{{"front":0,"tabs":[{{"root":{{"kind":"stack","shown":0,"members":[{leaf},{{"kind":"stack","shown":0,"members":[{leaf},{leaf}]}}]}}}}]}}]"#)),
        ("a by_supervisor that is not yes or no", r#"[{"front":0,"tabs":[{"root":{"kind":"leaf","by_supervisor":1,"agent":{"kind":"none"}}}]}]"#.to_string()),
        ("a frame from no corner", format!(r#"[{{"frame":{{"x":0,"y":0,"width":1,"height":1}},"front":0,"tabs":[{{"root":{leaf}}}]}}]"#)),
        ("a frame missing a side", format!(r#"[{{"frame":{{"origin":"top_left","x":0,"y":0,"width":1}},"front":0,"tabs":[{{"root":{leaf}}}]}}]"#)),
        ("windows that are not a list", "{}".to_string()),
    ];
    for (what, windows) in cases {
        let bytes = format!(r#"{{"format":2,"name":"n","saved_at":1,"windows":{windows}}}"#);
        assert_eq!(parse_snapshot(bytes.as_bytes()), Err(ReadError::Corrupt), "{what}: read without complaint");
    }
    // No `windows` at all -- what a format 1 file looks like to a reader that
    // only checked the number.
    let bytes = format!(r#"{{"format":2,"name":"n","saved_at":1,"root":{leaf}}}"#);
    assert_eq!(parse_snapshot(bytes.as_bytes()), Err(ReadError::Corrupt));
    // The control: the same shape, whole, reads.
    let bytes = format!(r#"{{"format":2,"name":"n","saved_at":1,"windows":[{{"front":0,"tabs":[{{"root":{leaf}}}]}}]}}"#);
    assert_eq!(parse_snapshot(bytes.as_bytes()), Ok(one_tab("n", SavedNode::Leaf(SavedLeaf::plain("", Agent::None)))));
}

/// What `emit` puts under `root` is a node no build from before windows
/// reads: those builds answer an unknown kind with "corrupt", which is the
/// point -- see `Project.zig`'s module comment.
#[test]
fn what_is_under_root_is_not_a_node_an_older_build_reads() {
    let text = emit(&one_tab("n", leaf("/a"))).unwrap();
    let v: serde_json::Value = serde_json::from_str(&text).unwrap();
    let kind = v["root"]["kind"].as_str().unwrap();
    assert!(kind != "leaf" && kind != "split", "{kind}");
}

// ---------------------------------------------------------------------------
// What a read puts right
// ---------------------------------------------------------------------------

#[test]
fn a_split_missing_its_right_child_is_corrupt_not_a_lopsided_tree() {
    let bytes = br#"{"name":"lopsided","saved_at":4,"root":{"kind":"split",
        "direction":"horizontal","ratio":0.5,
        "left":{"kind":"leaf","cwd":"/a"}}}"#;
    assert_eq!(parse_snapshot(bytes), Err(ReadError::Corrupt));
}

#[test]
fn truncated_json_is_corrupt() {
    let root = SavedNode::Split { axis: Axis::Horizontal, ratio: 0.62, left: Box::new(leaf("/a")), right: Box::new(leaf("/b")) };
    let full = emit(&one_tab("cutoff", root)).unwrap();
    assert_eq!(parse_snapshot(&full.as_bytes()[..full.len() / 2]), Err(ReadError::Corrupt));
}

/// **The floor under every key a format grows without a new number.** A file
/// with keys this build does not know must still open, with everything it
/// does know read correctly. The readers look keys up by name and ignore the
/// rest; this test is what keeps a stricter reader from breaking that.
#[test]
fn a_file_with_fields_this_build_does_not_know_still_reads() {
    let bytes = br#"{"name":"with more","saved_at":9,"flavour":2,
        "root":{"kind":"split","direction":"vertical","ratio":0.25,"weight":3,
          "left":{"kind":"leaf","cwd":"/a","title":"t","history":"h.history",
                  "scrollback":"0.snap","colour":{"r":1}},
          "right":{"kind":"leaf","unheard_of":[1,2,3]}}}"#;
    let snap = parse_snapshot(bytes).unwrap();
    assert_eq!(
        snap.tabs().next(),
        Some(&SavedNode::Split {
            axis: Axis::Vertical,
            ratio: 0.25,
            left: Box::new(SavedNode::Leaf(SavedLeaf {
                cwd: "/a".to_string(),
                title: "t".to_string(),
                title_chosen: false,
                history: "h.history".to_string(),
                scrollback: "0.snap".to_string(),
                by_supervisor: false,
                supervisor_seat: Some(false),
                color: Some(PaneColor::None),
                workers: Some(Workers::Allowed),
                shielded: Some(false),
                agent: Agent::Unknown,
            })),
            right: Box::new(SavedNode::Leaf(SavedLeaf::plain("", Agent::Unknown))),
        })
    );
}

#[test]
fn a_scrollback_name_is_only_what_a_save_writes() {
    for ok in ["0.snap", "12.snap", "00000000000000000001.snap"] {
        assert!(is_scrollback_name(ok), "{ok:?} should be accepted");
    }
    for bad in [
        "",
        ".snap",
        "a.snap",
        "-1.snap",
        "0.SNAP",
        "0.snap.tmp",
        "0",
        "../0.snap",
        "0/1.snap",
        "..\\0.snap",
        "C:\\x\\0.snap",
        "１.snap", // full-width digit: not ASCII
        "000000000000000000001.snap", // 21 digits
    ] {
        assert!(!is_scrollback_name(bad), "{bad:?} should be refused");
    }
}

/// The case `is_scrollback_name` exists for: a project file is, through this
/// field, a list of files the core may delete. A name reaching outside the
/// snapshot directory is dropped and the rest of the pane still loads.
#[test]
fn a_scrollback_name_that_reaches_outside_is_dropped_and_the_pane_still_loads() {
    let bytes = br#"{"name":"p","saved_at":1,
        "root":{"kind":"leaf","cwd":"/a","scrollback":"..\\..\\Users\\x\\keep.snap"}}"#;
    let snap = parse_snapshot(bytes).expect("one bad field must not cost the project");
    assert_eq!(snap.tabs().next(), Some(&SavedNode::Leaf(SavedLeaf::plain("/a", Agent::Unknown))));
}

/// **Read and written back unchanged**, which is a different promise from "an
/// unknown field does not make the read fail": that one keeps the project
/// opening, this one keeps the counter from being reset by a round trip
/// through this build.
#[test]
fn next_scrollback_survives_a_read_and_a_write() {
    let bytes = br#"{"name":"p","saved_at":1,"next_scrollback":12,"root":{"kind":"leaf","scrollback":"11.snap"}}"#;
    let snap = parse_snapshot(bytes).unwrap();
    assert_eq!(snap.next_scrollback, Some(12));
    let again = emit(&snap).unwrap();
    assert!(again.contains(",\"next_scrollback\":12,"), "{again}");
    assert_eq!(parse_snapshot(again.as_bytes()).unwrap(), snap);
}

/// Task 3491: the panes the supervisor opened are written by name after
/// the counter and before the windows, and a format 3 file's copy of the
/// key is not that format's.
#[test]
fn opened_by_supervisor_survives_a_read_and_a_write() {
    let mut snap = one_tab("p", leaf("/a"));
    snap.next_scrollback = Some(3);
    snap.opened_by_supervisor = vec!["0.snap".into(), "2.snap".into()];
    let text = emit(&snap).unwrap();
    assert!(text.contains(",\"next_scrollback\":3,\"opened_by_supervisor\":[\"0.snap\",\"2.snap\"],\"windows\":"), "{text}");
    assert_eq!(parse_snapshot(text.as_bytes()).unwrap(), snap);

    // Empty is left out; format 3 ignores the key; a bad or repeated name
    // is Corrupt.
    let plain = one_tab("p", leaf("/a"));
    assert!(!emit(&plain).unwrap().contains("opened_by_supervisor"));
    let old = br#"{"format":3,"name":"p","saved_at":1,"opened_by_supervisor":["1.snap"],"windows":[{"front":0,"tabs":[{"root":{"kind":"leaf","agent":{"kind":"none"}}}]}]}"#;
    assert!(parse_snapshot(old).unwrap().opened_by_supervisor.is_empty());
    for list in ["\"1.snap\"", "[1]", "[\"not a name\"]", "[\"1.snap\",\"1.snap\"]", "null"] {
        let bytes = format!("{{\"format\":4,\"name\":\"p\",\"saved_at\":1,\"opened_by_supervisor\":{list},\"windows\":[{{\"front\":0,\"tabs\":[{{\"root\":{{\"kind\":\"leaf\",\"agent\":{{\"kind\":\"none\"}}}}}}]}}]}}");
        assert_eq!(parse_snapshot(bytes.as_bytes()), Err(ReadError::Corrupt), "{list}");
    }
}

#[test]
fn direction_strings_match_project_zig_not_layout_rs() {
    assert_eq!(direction_str(Axis::Horizontal), "horizontal");
    assert_eq!(direction_str(Axis::Vertical), "vertical");
    assert_eq!(direction_from_str("horizontal"), Some(Axis::Horizontal));
    assert_eq!(direction_from_str("vertical"), Some(Axis::Vertical));
    assert_eq!(direction_from_str("h"), None);
    assert_eq!(direction_from_str("v"), None);
}

// ---------------------------------------------------------------------------
// A caller that saves one tab
// ---------------------------------------------------------------------------

fn three_tabs() -> Snapshot {
    Snapshot {
        name: "p".to_string(),
        saved_at: 1,
        group: Some("g".to_string()),
        color: PaneColor::None,
        windows: vec![
            Window {
                frame: Some(Frame { origin: Origin::TopLeft, x: 1.0, y: 2.0, width: 3.0, height: 4.0 }),
                front: 1,
                tabs: vec![Tab::unnamed(leaf("/first")), Tab::unnamed(leaf("/second"))],
            },
            Window { frame: None, front: 0, tabs: vec![Tab::unnamed(leaf("/other window"))] },
        ],
        next_scrollback: Some(5), opened_by_supervisor: Vec::new(),
    }
}

/// The one tab a picture of the project shows is the one in front in the
/// window in front, not whichever happens to be written first.
#[test]
fn the_tab_in_front_is_the_first_windows_front_tab() {
    let was = three_tabs();
    assert_eq!(was.windows[0].front, 1);
    assert_eq!(was.front_tab(), Some(&was.windows[0].tabs[1].root));
    // A front that names no tab falls back to the first, and a project with
    // nothing in it has none.
    let mut odd = was.clone();
    odd.windows[0].front = 9;
    assert_eq!(odd.front_tab(), Some(&was.windows[0].tabs[0].root));
    let blank = Snapshot { name: "p".to_string(), saved_at: 1, group: None, color: PaneColor::None, windows: Vec::new(), next_scrollback: None , opened_by_supervisor: Vec::new() };
    assert_eq!(blank.front_tab(), None);
}

/// Every snapshot of a project is in one directory, so what a save counts as
/// taken -- and must not prune -- is every name in every tab, not the names
/// of the tab being saved.
#[test]
fn the_snapshot_names_of_a_project_are_those_of_every_tab_and_window() {
    let named = |cwd: &str, snap: &str| {
        SavedNode::Leaf(SavedLeaf { scrollback: snap.to_string(), ..SavedLeaf::plain(cwd, Agent::None) })
    };
    let mut p = three_tabs();
    p.windows[0].tabs[0].root =
        SavedNode::Split { axis: Axis::Horizontal, ratio: 0.5, left: Box::new(named("/a", "0.snap")), right: Box::new(leaf("/b")) };
    p.windows[0].tabs[1].root = named("/c", "4.snap");
    p.windows[1].tabs[0].root = named("/d", "2.snap");
    assert_eq!(p.scrollback_names(), ["0.snap", "4.snap", "2.snap"]);
    assert_eq!(p.pane_count(), 4);
}

// ---------------------------------------------------------------------------
// Writing over what is there
// ---------------------------------------------------------------------------

/// **The first write over a format 1 file keeps it as `.prev`**, even when
/// the project has not changed at all -- the case that otherwise writes
/// nothing, and would leave the file in the old format for good.
#[test]
fn a_format_1_file_is_kept_when_it_is_first_written_over() {
    use polter_settings_shell::projects::{plan_for, Existing, WriteKind, WritePlan};

    let old = br#"{"name":"p","saved_at":1,"root":{"kind":"leaf","cwd":"/a"}}"#;
    // What a host that cannot tell who is in a pane saves for the same tab.
    let same = Snapshot { saved_at: 9, ..one_tab("p", SavedNode::Leaf(SavedLeaf::plain("/a", Agent::Unknown))) };
    assert_eq!(parse_snapshot(old).unwrap().windows, same.windows, "the control: nothing but the time differs");

    let found = found_on_disk(old, &same);
    assert_eq!(found, Existing::Read { layout_changed: true, only_the_time_changed: false });
    assert_eq!(plan_for(WriteKind::Save, found), WritePlan::Write { keep_previous: true });

    // The same project already in this format: nothing but the time, so
    // nothing is written -- as before.
    let current = emit(&Snapshot { saved_at: 1, ..same.clone() }).unwrap();
    let found = found_on_disk(current.as_bytes(), &same);
    assert_eq!(found, Existing::Read { layout_changed: false, only_the_time_changed: true });
    assert_eq!(plan_for(WriteKind::Save, found), WritePlan::Unchanged);
}

#[test]
fn what_a_save_finds_is_compared_over_every_tab_and_window() {
    use polter_settings_shell::projects::Existing;

    let was = three_tabs();
    let disk = emit(&was).unwrap();
    let found = |new: &Snapshot| found_on_disk(disk.as_bytes(), new);

    assert_eq!(found(&Snapshot { saved_at: 2, ..was.clone() }), Existing::Read { layout_changed: false, only_the_time_changed: true });

    // A directory in the second window: a change, not of layout.
    let mut moved = was.clone();
    moved.windows[1].tabs[0].root = leaf("/elsewhere");
    assert_eq!(found(&moved), Existing::Read { layout_changed: false, only_the_time_changed: false });

    // A split in the second tab, a tab fewer, a window fewer: layout.
    let mut split = was.clone();
    split.windows[0].tabs[1].root =
        SavedNode::Split { axis: Axis::Vertical, ratio: 0.5, left: Box::new(leaf("/second")), right: Box::new(leaf("/x")) };
    let mut fewer_tabs = was.clone();
    fewer_tabs.windows[0].tabs.pop();
    fewer_tabs.windows[0].front = 0;
    let mut fewer_windows = was.clone();
    fewer_windows.windows.pop();
    for new in [&split, &fewer_tabs, &fewer_windows] {
        assert_eq!(found(new), Existing::Read { layout_changed: true, only_the_time_changed: false });
    }

    // The group alone: a change.
    assert_eq!(found(&Snapshot { group: None, ..was.clone() }), Existing::Read { layout_changed: false, only_the_time_changed: false });

    // Not a project, and a project from a later format: kept, never read.
    assert_eq!(found_on_disk(b"{not json", &was), Existing::Unreadable);
    let later = format!(r#"{{"format":{},"name":"p","saved_at":1,"windows":[]}}"#, FORMAT_VERSION + 1);
    assert_eq!(found_on_disk(later.as_bytes(), &was), Existing::Unreadable);
}

// ---------------------------------------------------------------------------
// Format 3: what a person marked on a pane, and the supervisor's seat
// ---------------------------------------------------------------------------

/// A one-pane format `format` file whose leaf has `extra` after its
/// scrollback (no leading comma) and `agent` as its agent.
fn one_leaf_file(format: i64, extra: &str, agent: &str) -> String {
    let sep = if extra.is_empty() { "" } else { "," };
    format!(
        r#"{{"format":{format},"name":"p","saved_at":1,"root":{{"kind":"moved-to-windows"}},"windows":[{{"front":0,"tabs":[{{"root":{{"kind":"leaf","cwd":"/a"{sep}{extra},"agent":{agent}}}}}]}}]}}"#
    )
}

fn the_leaf(snap: &Snapshot) -> SavedLeaf {
    leaves(snap.tabs().next().unwrap())[0].clone()
}

#[test]
fn the_four_marks_are_written_after_by_supervisor_in_order_and_only_when_not_the_default() {
    let marked = SavedLeaf {
        by_supervisor: true,
        supervisor_seat: Some(true),
        color: Some(PaneColor::Orange),
        workers: Some(Workers::Refused),
        shielded: Some(true),
        ..SavedLeaf::plain("/a", Agent::None)
    };
    let bytes = emit(&one_tab("p", SavedNode::Leaf(marked.clone()))).unwrap();
    assert!(
        bytes.contains(r#""cwd":"/a","by_supervisor":true,"supervisor_seat":true,"color":"orange","workers":"refused","shielded":true,"agent":{"kind":"none"}"#),
        "{bytes}"
    );
    assert!(bytes.starts_with(r#"{"format":4,"#), "{bytes}");
    assert_eq!(the_leaf(&parse_snapshot(bytes.as_bytes()).unwrap()), marked);

    // The defaults are not written at all.
    let plain = emit(&one_tab("p", leaf("/a"))).unwrap();
    for key in ["supervisor_seat", "color", "workers", "shielded"] {
        assert!(!plain.contains(key), "{key} in {plain}");
    }
}

#[test]
fn every_colour_is_written_by_its_name_and_read_back() {
    for c in PaneColor::ALL {
        assert_eq!(PaneColor::from_name(c.name()), Some(c));
        assert_eq!(PaneColor::ALL[c.index()], c);
        let leaf = SavedLeaf { color: Some(c), ..SavedLeaf::plain("/a", Agent::None) };
        let bytes = emit(&one_tab("p", SavedNode::Leaf(leaf.clone()))).unwrap();
        assert_eq!(bytes.contains(r#""color""#), c != PaneColor::None, "{bytes}");
        assert_eq!(the_leaf(&parse_snapshot(bytes.as_bytes()).unwrap()), leaf);
    }
}

/// A `None` -- the host could not tell yet -- is written as the default:
/// the file cannot say "not known". Filling it from the file first is the
/// saver's job (`polter_projects`), and it is tested there.
#[test]
fn a_mark_not_known_yet_is_written_as_the_default() {
    let unknown = SavedLeaf { supervisor_seat: None, color: None, workers: None, shielded: None, ..SavedLeaf::plain("/a", Agent::None) };
    assert_eq!(emit(&one_tab("p", SavedNode::Leaf(unknown))).unwrap(), emit(&one_tab("p", leaf("/a"))).unwrap());
}

#[test]
fn a_mark_with_a_value_a_writer_never_writes_is_corrupt_and_not_the_default() {
    let none = r#"{"kind":"none"}"#;
    for (why, extra) in [
        ("a colour not in the palette", r#""color":"magenta""#),
        ("a colour that is not a string", r#""color":5"#),
        ("workers allowed, which is never written", r#""workers":"allowed""#),
        ("workers as a boolean", r#""workers":true"#),
        ("shielded false, which is never written", r#""shielded":false"#),
        ("shielded as a word", r#""shielded":"yes""#),
        ("a seat that is false", r#""supervisor_seat":false"#),
        ("a seat that is a number", r#""supervisor_seat":1"#),
    ] {
        assert_eq!(parse_snapshot(one_leaf_file(3, extra, none).as_bytes()), Err(ReadError::Corrupt), "{why}");
        // A format 2 file never had these keys, so they mean nothing there.
        assert!(parse_snapshot(one_leaf_file(2, extra, none).as_bytes()).is_ok(), "{why}, in format 2");
    }
    // The one name of the default a writer does not write still reads.
    assert_eq!(the_leaf(&parse_snapshot(one_leaf_file(3, r#""color":"none""#, none).as_bytes()).unwrap()).color, Some(PaneColor::None));
}

#[test]
fn a_format_2_file_has_no_marks_and_its_seat_is_where_its_supervisor_was() {
    let sup = r#"{"kind":"agent","role":"r","cli":"claude","session":"s","supervisor":true}"#;
    let marks = r#""color":"orange","workers":"refused","shielded":true,"supervisor_seat":true"#;
    let l = the_leaf(&parse_snapshot(one_leaf_file(2, marks, sup).as_bytes()).unwrap());
    assert_eq!((l.supervisor_seat, l.color, l.workers, l.shielded), (Some(true), Some(PaneColor::None), Some(Workers::Allowed), Some(false)));
    let nobody = the_leaf(&parse_snapshot(one_leaf_file(2, marks, r#"{"kind":"none"}"#).as_bytes()).unwrap());
    assert_eq!(nobody.supervisor_seat, Some(false), "a seat key in format 2 is not read");
    // And written again, it is format 4 with the seat.
    let again = emit(&parse_snapshot(one_leaf_file(2, "", sup).as_bytes()).unwrap()).unwrap();
    assert!(again.starts_with(r#"{"format":4,"#) && again.contains(r#""supervisor_seat":true"#), "{again}");
}

/// In format 3 the seat is the pane's and the agent's `supervisor` says
/// only who that agent was: an agent that was the supervisor in a pane
/// without the seat gives that pane no seat.
#[test]
fn in_format_3_the_seat_is_read_from_its_own_key_only() {
    let sup = r#"{"kind":"agent","role":"r","cli":"claude","session":"s","supervisor":true}"#;
    let l = the_leaf(&parse_snapshot(one_leaf_file(3, "", sup).as_bytes()).unwrap());
    assert_eq!(l.supervisor_seat, Some(false));
    let seat = the_leaf(&parse_snapshot(one_leaf_file(3, r#""supervisor_seat":true"#, r#"{"kind":"none"}"#).as_bytes()).unwrap());
    assert_eq!(seat.supervisor_seat, Some(true));
}

#[test]
fn two_seats_are_none() {
    let seated = |cwd: &str| SavedNode::Leaf(SavedLeaf { supervisor_seat: Some(true), ..SavedLeaf::plain(cwd, Agent::None) });
    let two = one_tab("p", SavedNode::Split { axis: Axis::Horizontal, ratio: 0.5, left: Box::new(seated("/a")), right: Box::new(seated("/b")) });
    let read = parse_snapshot(emit(&two).unwrap().as_bytes()).unwrap();
    let seats: Vec<Option<bool>> = leaves(read.tabs().next().unwrap()).iter().map(|l| l.supervisor_seat).collect();
    assert_eq!(seats, vec![Some(false), Some(false)]);
    // One is one.
    let one = one_tab("p", SavedNode::Split { axis: Axis::Horizontal, ratio: 0.5, left: Box::new(seated("/a")), right: Box::new(leaf("/b")) });
    let read = parse_snapshot(emit(&one).unwrap().as_bytes()).unwrap();
    let seats: Vec<Option<bool>> = leaves(read.tabs().next().unwrap()).iter().map(|l| l.supervisor_seat).collect();
    assert_eq!(seats, vec![Some(true), Some(false)]);
}

#[test]
fn a_format_5_file_is_refused_as_too_new() {
    assert_eq!(parse_snapshot(one_leaf_file(5, "", r#"{"kind":"none"}"#).as_bytes()), Err(ReadError::TooNew { found: 5 }));
}

// ---------------------------------------------------------------------------
// Titles somebody chose (format 3, task 1722)
// ---------------------------------------------------------------------------

/// A file of one tab, whose tab object is `{"root":<leaf with extra>}` and
/// then `tab_extra` (with its leading comma) -- for the tab's own keys.
fn one_tab_file(format: i64, leaf_extra: &str, tab_extra: &str) -> String {
    let sep = if leaf_extra.is_empty() { "" } else { "," };
    format!(
        r#"{{"format":{format},"name":"p","saved_at":1,"root":{{"kind":"moved-to-windows"}},"windows":[{{"front":0,"tabs":[{{"root":{{"kind":"leaf","cwd":"/a"{sep}{leaf_extra},"agent":{{"kind":"none"}}}}{tab_extra}}}]}}]}}"#
    )
}

#[test]
fn a_chosen_title_is_written_right_after_the_title_and_a_tab_name_after_the_root() {
    let chosen = SavedLeaf { title: "dev server".into(), title_chosen: true, history: "h".into(), ..SavedLeaf::plain("/a", Agent::None) };
    let snap = Snapshot {
        color: PaneColor::None,
        windows: vec![Window { frame: None, front: 0, tabs: vec![Tab { root: SavedNode::Leaf(chosen.clone()), title: Some("web".into()) }] }],
        ..one_tab("p", leaf("/a"))
    };
    let bytes = emit(&snap).unwrap();
    assert!(bytes.contains(r#""title":"dev server","title_chosen":true,"history":"h","agent""#), "{bytes}");
    assert!(bytes.contains(r#"{"kind":"none"}},"title":"web"}]"#), "{bytes}");
    assert_eq!(parse_snapshot(bytes.as_bytes()).unwrap(), snap);
}

#[test]
fn nothing_chosen_writes_no_key() {
    // A program's title is written as what the pane showed, unchosen.
    let program = SavedLeaf { title: "vim app.js".into(), ..SavedLeaf::plain("/a", Agent::None) };
    let bytes = emit(&one_tab("p", SavedNode::Leaf(program))).unwrap();
    assert!(!bytes.contains("title_chosen"), "{bytes}");
    assert!(bytes.contains(r#""title":"vim app.js""#), "{bytes}");
    // Chosen with no name, and a tab named "", are written as nothing.
    let empty = SavedLeaf { title_chosen: true, ..SavedLeaf::plain("/a", Agent::None) };
    let snap = Snapshot {
        color: PaneColor::None,
        windows: vec![Window { frame: None, front: 0, tabs: vec![Tab { root: SavedNode::Leaf(empty), title: Some(String::new()) }] }],
        ..one_tab("p", leaf("/a"))
    };
    assert_eq!(emit(&snap).unwrap(), emit(&one_tab("p", leaf("/a"))).unwrap());
}

#[test]
fn a_title_key_a_writer_never_writes_is_corrupt() {
    for (why, leaf_extra, tab_extra) in [
        ("chosen written false", r#""title":"t","title_chosen":false"#, ""),
        ("chosen as a word", r#""title":"t","title_chosen":"yes""#, ""),
        ("chosen with no title", r#""title_chosen":true"#, ""),
        ("chosen with an empty title", r#""title":"","title_chosen":true"#, ""),
        ("a tab named the empty string", "", r#","title":"""#),
        ("a tab name that is a number", "", r#","title":1"#),
        ("a tab name that is null", "", r#","title":null"#),
    ] {
        assert_eq!(parse_snapshot(one_tab_file(3, leaf_extra, tab_extra).as_bytes()), Err(ReadError::Corrupt), "{why}");
        // Before format 3 neither key meant anything: read, and not read as chosen.
        let two = parse_snapshot(one_tab_file(2, leaf_extra, tab_extra).as_bytes()).unwrap_or_else(|e| panic!("{why}, in format 2: {e:?}"));
        assert_eq!(two.windows[0].tabs[0].title, None, "{why}, in format 2");
        assert!(!the_leaf(&two).title_chosen, "{why}, in format 2");
    }
    // The control: each said the way it is written reads.
    let ok = parse_snapshot(one_tab_file(3, r#""title":"t","title_chosen":true"#, r#","title":"web""#).as_bytes()).unwrap();
    assert!(the_leaf(&ok).title_chosen);
    assert_eq!(ok.windows[0].tabs[0].title.as_deref(), Some("web"));
    // And a format 2 file's true is not the user's either.
    let two = parse_snapshot(one_tab_file(2, r#""title":"t","title_chosen":true"#, r#","title":"web""#).as_bytes()).unwrap();
    assert!(!the_leaf(&two).title_chosen);
    assert_eq!(two.windows[0].tabs[0].title, None);
}

/// Task 1796: a project's colour is a pane colour but purple, read back
/// and written after the group; anything else is Corrupt, and before
/// format 3 there is no such key.
#[test]
fn a_projects_colour_is_a_pane_colour_but_purple_and_anything_else_is_corrupt() {
    let file = |format: u32, color: &str| {
        format!(r#"{{"format":{format},"name":"p","saved_at":1,"root":{{"kind":"moved-to-windows"}}{color},"windows":[]}}"#)
    };
    for c in PaneColor::ALL {
        let read = parse_snapshot(file(3, &format!(r#","color":"{}""#, c.name())).as_bytes());
        match c {
            PaneColor::None | PaneColor::Purple => assert_eq!(read, Err(ReadError::Corrupt), "{c:?}"),
            _ => {
                let s = read.unwrap_or_else(|e| panic!("{c:?}: {e:?}"));
                assert_eq!(s.color, c);
                assert!(emit(&s).unwrap().contains(&format!(r#","color":"{}","windows""#, c.name())));
            }
        }
    }
    for bad in [r#","color":"magenta""#, r#","color":"""#, r#","color":5"#, r#","color":null"#] {
        assert_eq!(parse_snapshot(file(3, bad).as_bytes()), Err(ReadError::Corrupt), "{bad}");
    }
    let none = parse_snapshot(file(3, "").as_bytes()).unwrap();
    assert_eq!(none.color, PaneColor::None);
    assert!(!emit(&none).unwrap().contains("color"));
    assert_eq!(parse_snapshot(file(2, r#","color":"teal""#).as_bytes()).unwrap().color, PaneColor::None);
}
