import Foundation

/// One cell's preview state, and every cell's (task 2634, #2140 M2; the
/// design's `INTERACTION.md` §一 终端格里的预览).
///
/// **This is the memory half of `PreviewLayout`, and it holds the shape
/// and not the numbers.** `PreviewLayout.split` answers *where* the
/// terminal and the preview go for one cell's width, its open flag and the
/// width the divider was dragged to; it is shared with the Windows host
/// line by line and has no memory of its own, on purpose -- a number the
/// two hosts agree on must not be a number that changes per cell.
///
/// What is here is what a cell remembers between two draws: whether its
/// preview is open, what its divider was dragged to, which file it is
/// showing and which ticket it may read it with. Every constant used below
/// is read from `ControlRoomLook.Preview` -- the same source
/// `PreviewLayout` reads -- so a ruling on the width of a preview is still
/// one edit; what is decided here is only where those numbers apply.
///
/// **No view in here.** A cell is named by a `String` the caller has (the
/// surface's id, in the app) and this type never learns what a surface is,
/// which is what lets it be tested with no app, no window and no terminal.
enum PreviewSlot {
    typealias Layout = PreviewLayout
    typealias Look = ControlRoomLook

    /// **The chat page's sidebar, for one group** (task 2775, the user's
    /// ruling of 2026-11-03).
    ///
    /// The chat page and the working-directories page **do not share one
    /// current file**: 群聊只能显示当前群聊天文件，工作目录自己的预览留在工作
    /// 目录. This is the earlier ruling that they did being overturned, so
    /// the two are two names and not one -- a file opened on the workdirs
    /// page is not the file the chat's sidebar is showing.
    ///
    /// **And the key carries the group**, which is the rest of the same
    /// ruling: 换群不能带他群预览. A `Store` remembers a cell by the `String`
    /// it is named with, so a key that named only the page would hand the
    /// group that was left's preview to the group that arrived.
    ///
    /// ⚠️ **Two prefixes and never one**, and neither is a surface's id: a
    /// terminal pane's preview is that pane's own (终端格里的预览是那一个格子
    /// 自己的), and no UUID has either shape.
    static func chatSidebarKey(group: String) -> String {
        "control-room-chat-sidebar/" + group
    }

    /// **The working-directories page's workbench, for one group.** Its own
    /// prefix for `chatSidebarKey`'s reason, and the group for the same
    /// reason again.
    static func workdirsKey(group: String) -> String {
        "control-room-workdirs/" + group
    }

    /// File tabs remember paths, not live web views or tickets. The one
    /// workdirs cell is reopened on selection, keeping preview memory bounded.
    struct Workbench: Equatable {
        struct File: Equatable, Identifiable {
            var workdirId: String
            var path: String
            var rel: String
            /// The tab is pinned: it stands before the unpinned ones, and
            /// Close Others / Close to the Right leave it open (task 3492).
            var pinned: Bool = false
            /// The page says this file has unsaved changes (`PreviewBridge`
            /// `dirty`). **Kept per tab so a close can refuse to throw the
            /// text away**; the page that edits it is not this type's
            /// business (task 3492).
            var dirty: Bool = false
            var id: String { path }

            /// Keep both the root and filename visible, including Unicode paths.
            func title(limit: Int = 32) -> String {
                guard limit > 0 else { return "" }
                guard path.count > limit else { return path }
                let head = (limit - 1) / 2
                return String(path.prefix(head)) + "…" + String(path.suffix(limit - head - 1))
            }
        }

        private(set) var files: [File] = []
        private(set) var selected: String?
        var current: File? { files.first { $0.id == selected } }

        mutating func open(_ file: File) {
            if let index = files.firstIndex(where: { $0.id == file.id }) {
                // **A tab already open keeps its own state**: the two flags
                // are the tab's, and a caller that names a path (a click in
                // the tree) has no opinion about them. Without this, opening
                // a pinned tab from the tree would quietly unpin it, and
                // selecting an unsaved tab would forget it was unsaved.
                var merged = file
                merged.pinned = files[index].pinned
                merged.dirty = files[index].dirty
                files[index] = merged
            } else if file.pinned {
                // A pinned tab goes to the end of the pinned run and never
                // after an unpinned one.
                let at = files.lastIndex { $0.pinned }.map { $0 + 1 } ?? 0
                files.insert(file, at: at)
            } else {
                files.append(file)
            }
            selected = file.id
        }

        /// Close one tab. **A tab whose page has unsaved changes is not
        /// closed unless `force` says so**: the caller asks the person first
        /// (`dirty` is the page's own word for it).
        @discardableResult
        mutating func close(_ path: String, force: Bool = false) -> Bool {
            guard let file = files.first(where: { $0.id == path }) else { return false }
            guard force || !file.dirty else { return false }
            remove { $0.id == path }
            return true
        }

        /// **Close Others**: every tab but `path`, and every pinned tab
        /// stays whatever it is (task 3492). Unsaved tabs stay too, unless
        /// `force`.
        mutating func closeOthers(than path: String, force: Bool = false) {
            guard files.contains(where: { $0.id == path }) else { return }
            remove { $0.id != path && !$0.pinned && (force || !$0.dirty) }
        }

        /// **Close to the Right**: the tabs after `path`, the pinned ones
        /// and the unsaved ones kept, unless `force`.
        mutating func closeToRight(of path: String, force: Bool = false) {
            guard let index = files.firstIndex(where: { $0.id == path }) else { return }
            let right = Set(files[(index + 1)...].map(\.id))
            remove { right.contains($0.id) && !$0.pinned && (force || !$0.dirty) }
        }

        /// **Close All**: every tab, pinned ones included. Unsaved tabs are
        /// the exception: they stay open unless `force`, because closing
        /// them is the one thing that would lose text.
        mutating func closeAll(force: Bool = false) {
            remove { force || !$0.dirty }
        }

        /// Pin or unpin one tab. **The order is the rule's**: pinned tabs
        /// stand first, and pinning puts the tab after the ones already
        /// pinned; unpinning puts it after the last pinned tab, before the
        /// unpinned ones.
        mutating func setPinned(_ path: String, _ pinned: Bool) {
            guard let index = files.firstIndex(where: { $0.id == path }) else { return }
            files[index].pinned = pinned
            let file = files.remove(at: index)
            let at: Int
            if pinned {
                at = files.lastIndex { $0.pinned }.map { $0 + 1 } ?? 0
            } else {
                at = files.firstIndex { !$0.pinned } ?? files.count
            }
            files.insert(file, at: at)
        }

        /// The page's answer about unsaved changes, for one tab.
        mutating func setDirty(_ path: String, _ dirty: Bool) {
            guard let index = files.firstIndex(where: { $0.id == path }) else { return }
            files[index].dirty = dirty
        }

        /// Whether leaving `path` now would throw unsaved text away -- **the
        /// one reason a switch or a close is not simply done** (task 3492;
        /// the supervisor's ruling of 2026-11-27).
        func unsaved(_ path: String) -> Bool {
            files.first(where: { $0.id == path })?.dirty == true
        }

        /// Whether any tab has unsaved changes -- what a bulk close leaves
        /// behind.
        var anyUnsaved: Bool { files.contains { $0.dirty } }

        /// The answer to "this file has unsaved changes -- save, discard or
        /// cancel?". **Cancel is the default**: a question about losing text
        /// must not lose it on Return. Save is not this model's -- 3493's
        /// editor saves, and the caller performs it and then clears the flag
        /// with `setDirty`; this model only knows that going on without
        /// either would throw the draft away.
        enum Draft: Equatable {
            case save, discard, cancel

            /// What Return presses when the question is put.
            static let `default`: Draft = .cancel
        }

        /// Apply the answer to a question about `path`: **true when the
        /// caller may go on**. Cancel never may; Save does not either (the
        /// caller saves first and clears the flag); only Discard clears it
        /// and lets the tab go.
        mutating func answered(_ path: String, _ answer: Draft) -> Bool {
            switch answer {
            case .cancel, .save:
                return false
            case .discard:
                setDirty(path, false)
                return true
            }
        }

        /// Remove every tab `closes` names. **The selection follows the same
        /// rule a single close had** (`3175`): the selected tab survives if
        /// it was not closed; otherwise the tab at its old place is selected,
        /// or the last one when it was the end; nothing selected stays
        /// nothing.
        private mutating func remove(where closes: (File) -> Bool) {
            guard files.contains(where: closes) else { return }
            let selectedID = selected
            let index = selectedID.flatMap { id in files.firstIndex { $0.id == id } }
            files.removeAll(where: closes)
            // Still selected: either the selected tab was not closed, or
            // there was none to begin with (which stays none).
            guard let index, !files.contains(where: { $0.id == selectedID }) else { return }
            // Prefer the tab at the old place; at the end use the left
            // neighbour.
            selected = files.isEmpty ? nil : files[min(index, files.count - 1)].id
        }
    }

    /// What one cell's preview is doing.
    struct State: Equatable {
        /// The preview is open in this cell.
        var open: Bool = false

        /// The width the divider was dragged to; nil for never dragged.
        ///
        /// ⚠️ **`nil` and a number are two different things**, and the
        /// difference is the design's: 预览默认占格子的一半 is what an
        /// *undecided* cell does, and a cell whose divider was put back to
        /// the default is undecided again. `PreviewLayout.split` takes
        /// exactly this distinction as its `draggedW`.
        var draggedW: CGFloat?

        /// The file this cell is showing, as a route's `rel`: empty is the
        /// ticket's own file, and empty is also a slot that is open with
        /// nothing picked yet (the design: 只点「文件」按钮打开时，右边先是
        /// 这个终端工作目录的「最近改过」，选一个才出内容). An open slot with
        /// no file is a state the page draws, not a reason to close it.
        var rel: String = ""

        /// The ticket the slot was handed, or empty for none.
        ///
        /// **Kept and never derived.** A ticket is minted by the core for
        /// one workdir and one scope, and it is the core's to mint: the
        /// slot holds what it was given. Empty is "no ticket yet", which is
        /// a slot that draws its own emptiness rather than asking for a
        /// file it has no right to read.
        var token: String = ""

        /// What the pane should show for this file (task 2779 S7B).
        ///
        /// **Not an optional `pluginPage`.** Nil would carry three different
        /// answers at once -- no plugin claims the file, a plugin claims it
        /// and its page could not be located, and a core that predates the
        /// field -- and the host would have to pick one, which is how an
        /// unloadable plugin page gets drawn as the file. The three cases are
        /// `PreviewTicket.Presentation`'s and the default is the one a preview
        /// had before plugins existed.
        ///
        /// **Held beside the ticket and never derived from it.** The two are
        /// different capabilities: the ticket reaches one file through the
        /// core, and a plugin page reaches one installed directory through a
        /// fence.
        var presentation: PreviewTicket.Presentation = .file
    }

    /// Every cell's state. There is no second place a cell's open flag
    /// lives; a store is the whole of the memory.
    struct Store: Equatable {
        private var states: [String: State] = [:]
        private var workbenches: [String: Workbench] = [:]

        func workbench(_ key: String) -> Workbench { workbenches[key] ?? Workbench() }

        mutating func setWorkbench(_ key: String, _ tabs: Workbench) {
            workbenches[key] = tabs
        }

        init() {}

        /// What the cell `key` is doing.
        ///
        /// **A value, not an optional.** A caller that has to unwrap is a
        /// caller that can forget to, and the answer for a cell nobody has
        /// touched is the same as for one explicitly closed: closed,
        /// never dragged, nothing open.
        func state(_ key: String) -> State { states[key] ?? State() }

        /// Open or close this cell's preview, and change nothing else.
        ///
        /// **Closing keeps the dragged width and the file**: the design's
        /// 「再按一次「文件」按钮，或者 ⌘\」 reopens what was closed. Opening a
        /// cell never dragged opens at the default; one dragged opens where
        /// it was left.
        mutating func set(_ key: String, open: Bool) {
            var s = state(key)
            s.open = open
            states[key] = s
        }

        /// Whether `key`'s preview is open, flipped: the whole of what a
        /// press of ⌘\ (or a press on the 「文件」button) does (task 2645).
        ///
        /// **`open = !open` and nothing else**, so that the two things a
        /// person can do -- the key and the button -- cannot come apart. It
        /// is a method on the store rather than a line in a view because a
        /// view cannot be asked what it did: the control room's chat page
        /// and window controller are outside the package the logic tests
        /// build (`tools/mac-logic-tests.json`), and a toggle written there
        /// could only ever be checked on a running application. Here it is
        /// one call on a value.
        ///
        /// Returns what it left the flag at, so a caller that logs or draws
        /// does not have to read it back and cannot read it before the
        /// write.
        @discardableResult
        mutating func toggle(_ key: String) -> Bool {
            let open = !state(key).open
            set(key, open: open)
            return open
        }

        /// The same flip, for the control room's right-hand sidebar: ⌘\ is
        /// the window's own key and it acts on **the sidebar of the group in
        /// front**, so the caller names that group's key rather than the
        /// flip working out a key for itself.
        ///
        /// ⚠️ **The key is a parameter and not a constant** (task 2775): the
        /// chat's sidebar is the current group's, and a store that reached
        /// for a name of its own could not be the group's.
        @discardableResult
        mutating func toggleSidebar(_ key: String) -> Bool { toggle(key) }

        /// The divider in this cell was dragged to `w`, or nil for "put it
        /// back to the default".
        ///
        /// **What is stored is what the drag asked for, before any clamp.**
        /// Clamping against the cell's width as it is *now* would remember a
        /// number that was only right for the window as it was then: a cell
        /// dragged while narrow, then widened, would reopen pinned to the
        /// old cell's limit instead of following the divider the person
        /// left. `PreviewLayout.split` clamps on the way out, against the
        /// width the cell has now, which is the only width that can be
        /// right.
        mutating func setDraggedW(_ key: String, _ w: CGFloat?) {
            var s = state(key)
            s.draggedW = w
            states[key] = s
        }

        /// The file this cell shows and the ticket it may read it with.
        /// Handed in together because a `rel` with no ticket is a file the
        /// slot cannot open: one call, so the two cannot come apart for a
        /// frame.
        ///
        /// `presentation` is the core's answer about what shows this file
        /// (`.file` for a file no plugin claims). It is **a parameter with no
        /// default**: a caller that has never heard of it has to write one
        /// down, and the day a preview can be drawn by a plugin is not a day
        /// a forgotten call site silently draws the file instead.
        mutating func setFile(
            _ key: String, rel: String, token: String, presentation: PreviewTicket.Presentation
        ) {
            var s = state(key)
            s.rel = rel
            s.token = token
            s.presentation = presentation
            states[key] = s
        }

        /// Everything about this cell is gone, and here is the token it was
        /// holding so it can be given back.
        ///
        /// Called when a pane closes or a tab does. **Nothing calls it for a
        /// cell that is merely not drawn**: a tab behind another keeps its
        /// cells' previews (the design: 切到 api，看到的是 api 自己的终端，
        /// api 有没有开预览是它自己的事；切回 frontend，它的预览还在).
        ///
        /// **It returns the ticket rather than closing it**, because a store
        /// that reached the core would be a store that needs a core, and
        /// this one is tested with no app at all. The caller closes what it
        /// is handed (`PreviewTicket.close`); an empty string is "there was
        /// nothing to give back", which is not a failure and not a token.
        @discardableResult
        mutating func forget(_ key: String) -> String {
            workbenches.removeValue(forKey: key)
            return states.removeValue(forKey: key)?.token ?? ""
        }

        /// Where a cell `cellW` wide puts the terminal and the preview.
        func split(_ key: String, cellW: CGFloat) -> Layout.Split {
            let s = state(key)
            return Layout.split(cellW: cellW, open: s.open, draggedW: s.draggedW)
        }
    }

    /// The widths a divider may be dragged to in a cell `cellW` wide, or nil
    /// when this cell has no divider -- narrower than the side-by-side
    /// threshold, or not a size at all.
    ///
    /// **The band is `PreviewLayout`'s, asked for and not worked out
    /// again**: the preview's least width at the narrow end, and what leaves
    /// the terminal its least width at the wide end. A second copy of
    /// `440`/`360` here is exactly the drift `PreviewLayout` exists to
    /// prevent, so what is held here is the *shape* -- a band, and nil when
    /// there is none -- and never the numbers.
    static func dragBand(cellW: CGFloat) -> ClosedRange<CGFloat>? {
        guard cellW.isFinite else { return nil }
        let w = max(cellW, 0)
        guard w >= CGFloat(Look.Preview.cellMinWidthSideBySide) else { return nil }
        let lo = CGFloat(Look.Preview.previewMinWidth)
        let hi = w - CGFloat(Look.Preview.terminalMinWidth)
        // A cell exactly at the threshold has `hi == lo` -- a band of one
        // width, and still a band. `hi` under `lo` is answered rather than
        // trapped, the way `PreviewLayout.clamped` answers it: a cell narrow
        // enough to have made them so is the least width the design names.
        return lo...max(hi, lo)
    }

    /// Where a drag to `x` in a cell `cellW` wide lands: inside this cell's
    /// band, or nil when it has none to drag in.
    static func dragged(cellW: CGFloat, to x: CGFloat) -> CGFloat? {
        guard let band = dragBand(cellW: cellW) else { return nil }
        return Layout.clamped(x, band.lowerBound, band.upperBound)
    }
}
