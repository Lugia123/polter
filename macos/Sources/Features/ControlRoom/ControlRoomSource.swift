import AppKit
import Combine
import SwiftUI
import Foundation

/// The control room's snapshot, fetched once and handed to everyone who
/// draws from it.
///
/// **Asked only when told, and once however many are listening.** The
/// control room's list and every terminal window's tab glyph draw from the
/// same snapshot. When the core says it changed -- a notification, posted on
/// the main thread by whoever receives `CONTROL_ROOM_CHANGED` -- this
/// fetches it one time, decodes it one time, and gives the result to each
/// listener. A listener that arrives later is given what is already here
/// and causes no fetch. Nothing in here may poll: a control room nothing is
/// happening in must not wake once (`dev-docs/poltergeist/control-room.md`,
/// 5.4 and 13.2).
///
/// The fetch is handed in as a closure with the core's buffer rule (write
/// into the buffer if it fits, always return the real length), so that
/// everything but the one C call can be run without the core.
final class ControlRoomFeed {
    typealias Fetch = (_ buffer: UnsafeMutablePointer<CChar>?, _ capacity: Int) -> Int
    typealias Listener = (ControlRoomSnapshot) -> Void

    /// Posted when the core says the control room's snapshot changed.
    static let changed = Notification.Name("PolterControlRoomChanged")

    /// The last snapshot that could be read; nil until there is one.
    /// **Nil is not an empty control room**: the core has not worked one
    /// out yet, and whoever draws from this draws nothing.
    private(set) var latest: ControlRoomSnapshot?

    private let fetch: Fetch
    private let center: NotificationCenter
    private var observer: NSObjectProtocol?
    private var listeners: [UUID: Listener] = [:]

    init(center: NotificationCenter = .default, fetch: @escaping Fetch) {
        self.fetch = fetch
        self.center = center
        // No queue: it runs where it is posted, which is the main thread.
        observer = center.addObserver(forName: Self.changed, object: nil, queue: nil) { [weak self] _ in
            self?.refresh()
        }
        // Whatever the core already has. After this, only a notice fetches.
        refresh()
    }

    deinit {
        if let observer { center.removeObserver(observer) }
    }

    /// Be handed every snapshot from now on, and the current one at once if
    /// there is one. Keep the token; the listening stops when it goes away.
    func listen(_ listener: @escaping Listener) -> AnyCancellable {
        let id = UUID()
        listeners[id] = listener
        if let latest { listener(latest) }
        return AnyCancellable { [weak self] in self?.listeners[id] = nil }
    }

    /// One fetch, one decode, everyone told. A notice with nothing readable
    /// behind it changes nothing: the listeners keep what they have.
    private func refresh() {
        guard let json = Self.read(fetch),
              let snapshot = try? JSONDecoder().decode(ControlRoomSnapshot.self, from: json) else { return }
        latest = snapshot
        for listener in listeners.values { listener(snapshot) }
    }

    /// The bytes the core has, or nil when it has none. Asks for the length
    /// first, then for the bytes with room for the NUL the core adds.
    static func read(_ fetch: Fetch) -> Data? {
        let length = fetch(nil, 0)
        guard length > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: length + 1)
        let written = buffer.withUnsafeMutableBufferPointer { fetch($0.baseAddress, $0.count) }
        // Longer than it said a moment ago: it was not written, so there is
        // nothing to read this time. The next notice asks again.
        guard written > 0, written < buffer.count else { return nil }
        return buffer.withUnsafeBufferPointer { Data(buffer: UnsafeBufferPointer(rebasing: $0[..<written])) }
    }
}

/// What the control room's views show: the list and which row is selected.
final class ControlRoomModel: ObservableObject {
    /// Nil until the core has a snapshot.
    @Published private(set) var list: ControlRoomList?
    /// The selected group. Read by everything; **written by the person
    /// through `choose`**, and by the two rules that may set it without
    /// them (a kept selection whose group is gone, and the group to open
    /// on).
    @Published private(set) var selection: String?
    /// The working directories of the selected group (task 2634, #2140 M2).
    @Published var workdirs: ControlRoomWorkdirs.Answer?
    var workdirsExplorerMemory = ControlRoomWorkdirs.ExplorerMemory()
    /// Refresh the working directories for the currently selected group.
    var onRefreshWorkdirs: () -> Void = {}
    func refreshWorkdirs() {
        onRefreshWorkdirs()
    }
    /// Whether the selection is one the person made -- a click, an arrow
    /// key, or what they had selected before a restart -- and not the row
    /// the control room opened on by itself. Only the person's own counts
    /// as looking at a row.
    private(set) var selectionIsThePersons = true
    /// False until the first snapshot since this control room was opened.
    private var hasOpened = false

    /// The selected row, whoever selected it.
    var selectedRow: ControlRoomList.Row? {
        list?.rows.first { $0.id == selection }
    }

    /// Whether the terminal on the right-hand side has the keyboard: its
    /// frame's edge says so. Written by `ControlRoomController`.
    @Published var detailHasKeyboard = false

    /// The last frame a terminal drew on the right-hand side, taken as it
    /// was given back, and which terminal that was. Written by
    /// `ControlRoomController`.
    @Published var frozen: (terminal: String, frame: CGImage)?

    /// `ControlRoomElsewhere.frame`, asked of what was last taken.
    func lastFrame(for detail: ControlRoomLending.Detail) -> CGImage? {
        ControlRoomElsewhere.frame(for: detail, frozen: frozen)
    }

    /// The title of the frame on the right while it holds a terminal; nil
    /// while it holds a sentence.
    var supervisorTitle: ControlRoomList.SupervisorTitle? {
        guard detail.terminal != nil else { return nil }
        return selectedRow?.supervisor
    }

    /// Told after every `choose`, including one that selects the row
    /// already selected: that is how a row the control room opened on
    /// becomes one the person is looking at.
    var onChoose: () -> Void = {}

    /// **The working-directories page's leave guard, while that page is in
    /// front** (task 3492). It takes the move the person asked for and a
    /// `stay` continuation, and returns true when the move may happen now;
    /// false when confirmation is needed. If confirmation is allowed, the page
    /// calls `leave` on Discard or a successful Save, and `stay` on Cancel or
    /// failure. With confirmation disabled the guard never retains either closure.
    var workdirsBeforeLeave: ((
        _ leave: @escaping () -> Void, _ stay: @escaping () -> Void, _ allowConfirmation: Bool
    ) -> Bool)?
    /// Which registration of the guard is in force, so a page that goes
    /// does not clear the one that replaced it just set.
    var workdirsLeaveOwner: UUID?

    /// **The one pre-check every entry that destroys the one live page
    /// calls** (task 3492): a change of tab, group, page, the overall view,
    /// closing this window, closing the tab group from a terminal, a
    /// "Close All Windows", or a quit.
    ///
    /// Runs `leave` when the page may go now (no guard, or nothing unsaved)
    /// and returns true; false when the page took the request, in which case
    /// it will call `leave` or `stay` once the person has answered.
    @discardableResult
    func leaveWorkdirs(then leave: @escaping () -> Void, stay: @escaping () -> Void = {}) -> Bool {
        if let before = workdirsBeforeLeave, !before(leave, stay, true) { return false }
        leave()
        return true
    }

    /// Queries the same guard without presenting a sheet or queueing a leave.
    func canLeaveWorkdirsImmediately() -> Bool {
        workdirsBeforeLeave?({}, {}, false) ?? true
    }

    /// Told which cards are wholly on screen, each time that changes.
    /// Written by `ControlRoomController`, which tells the core.
    var onCardsInSight: ([String]) -> Void = { _ in }

    /// **The one place the overall view is closed on the way to a group**
    /// (task 2149, slice 2; the supervisor's ruling of 2026-10-25).
    ///
    /// Four doors lead to a group: `choose` -- a press on a row, an arrow
    /// key, and the two things that arrive as a press, the notification jump
    /// (`ControlRoomController.show(_:selecting:)`) and a group just made
    /// (`selectMadeGroup`) -- and `goToSupervisor`, which is the keyboard
    /// going into a group's own terminal. Three of the four already come
    /// through `choose`; the two that own a door of their own call this.
    /// Written once so that a fifth door has one obvious thing to call, and
    /// so that "going to a group puts that group's page back" is one rule
    /// and not four copies that drift.
    private func closeOverallForAGroup() {
        guard showingOverall else { return }
        leaveOverall()
    }

    /// The person selected `id` (nil for nothing).
    func choose(_ id: String?) {
        let apply = {
            self.selectionIsThePersons = true
            if self.selection != id { self.selection = id }
            // **The person asking for a group takes the overall view out of
            // front** (task 2149, slice 2), and this is the only place that is
            // known: a press on a row in the list is asking for that group, and
            // leaving the whole of Polter up over it would ignore the press.
            //
            // **Here and not in the listener**, which was the first try. The
            // listener sees every snapshot, and a snapshot the list caused by
            // itself -- the same group, still selected, arriving again every two
            // seconds -- arrives with `selectionIsThePersons` already true, so
            // the overall view closed itself a couple of seconds after it
            // opened. Whether the *person* asked is a fact about this call.
            self.closeOverallForAGroup()
            self.onChoose()
        }
        // **The working-directories page's one live page goes with a change
        // of group**, so its unsaved text is asked about first (task 3492).
        // Re-choosing the group already selected destroys nothing, so it
        // does not ask.
        if selection != id {
            if !leaveWorkdirs(then: apply) { return }
        } else {
            apply()
        }
    }

    /// The selected row, when looking at it is the person's doing; nil
    /// when nothing is selected or the control room picked it.
    var rowBeingLookedAt: ControlRoomList.Row? {
        guard selectionIsThePersons else { return nil }
        return list?.rows.first { $0.id == selection }
    }
    /// What the right-hand side shows. Written by whoever runs the lending
    /// (`ControlRoomController`); the views only read it.
    @Published var detail: ControlRoomLending.Detail = .nothingSelected
    /// The person asked, on the right-hand side, for the terminal they had
    /// taken back.
    var askForTerminal: () -> Void = {}
    /// Which page of the right side each group has in front (task 2015,
    /// Q5; API.md §4): the host's, for the life of the process, never the
    /// core's. A group not in here is on its supervisor's page.
    @Published var pages: [String: ControlRoomPage] = [:]
    /// Called as the supervisor's page is left: the terminal there stays
    /// lent and is hidden, and the controller takes the keyboard out of it
    /// first, so that nothing is typed into a terminal nobody can see.
    var leavingSupervisorPage: () -> Void = {}
    /// Called as the chat page is left, for the same reason: its chat stays
    /// open and is hidden, and the keyboard is taken out of it first.
    var leavingChatPage: () -> Void = {}
    /// What Return does while the task page has the keyboard; nil while it
    /// has not. Taken by the window's content view before anything else
    /// sees the key (`ControlRoomController`, task 2039 round 4).
    var taskPageReturn: (() -> Void)?
    /// Where ⌘⌥←/→ puts the keyboard while the chat page is drawn; nil while
    /// it is not.
    ///
    /// **The chat page's own door, and the same shape as `taskPageReturn`**
    /// (task 2645): the page is inside the package the logic tests leave out
    /// (`ControlRoomChat.swift` imports GhosttyKit and makes real terminals),
    /// so the only thing that can be checked about the two chords is the
    /// decision -- `ControlRoomSidebar.wanted` -- and this is how the
    /// decision reaches a window. Set in the chat page's `onAppear` and
    /// cleared as it leaves, so that a page nobody can see is not where a
    /// key goes.
    ///
    /// **Nil is "no chat page is drawn"**, which is not the same as "the
    /// chord does nothing": the window asks this after it has already been
    /// told the press is one of ours, and a nil here means the press belongs
    /// to the page that is in front instead.
    var sidebarFocus: ((ControlRoomSidebar.Side) -> Void)?
    /// What the right side's pages ask the core (task 2015); nothing until
    /// the controller hands it the core.
    var pageSource: ControlRoomPageSource = .none
    /// The left panel's bottom line's door (task 2149), in the spelling
    /// `ControlRoomOverall` can compile against; the controller fills it in
    /// from `pageSource` (`ControlRoomPerfPage.overallAsk`). Nil -- until
    /// then, and wherever there is no core -- means the panel carries no
    /// such line, and its rows run down to the allowance block as they did.
    ///
    /// **A name of its own rather than a second spelling of `pageSource`**:
    /// this file is compiled without the core as well
    /// (`tools/mac-logic-tests.json`), and `ControlRoomPageSource` names
    /// `GhosttyKit`.
    var overallAsk: ControlRoomOverall.Ask?
    /// **Whether the right side is showing the overall view instead of a
    /// group** (task 2149, slice 2): the whole of Polter, which belongs to no
    /// group, so it is a selection of its own and not a page of one.
    ///
    /// The supervisor's ruling of 2026-10-25: the overall view stands beside
    /// "a group is selected" rather than being a fifth page of a group's --
    /// and coming back to a group puts that group back on the page it was
    /// left on (`pages`), which a fifth page would have had to remember
    /// twice.
    ///
    /// **The host's, never the core's** (the same split as `pages`): which of
    /// the two a person is looking at is not a fact about the machine.
    @Published var showingOverall = false
    /// The chat page's terminals (task 2015); nil until the controller
    /// makes it.
    var chatContainer: ControlRoomChatContainer?
    /// The groups whose chat's program ended, which the chat page shows
    /// one sentence for until the person asks again.
    @Published var chatEnded: Set<String> = []
    /// Return on the list: go to the selected group's supervisor in its own
    /// tab, with the keyboard -- what Return does on Windows' list
    /// (`control_room.rs::go_to_supervisor`), task 1551.
    ///
    /// **The doing is `onGoToSupervisor`**, which the controller fills in;
    /// this is the door, and it is a door onto a group's terminal like a
    /// press on a row is onto its page, so it closes the overall view the
    /// same way (`closeOverallForAGroup`). Both callers -- the list's Return
    /// and the row menu's "go to supervisor" -- come through here, and the
    /// row menu's own press already goes through `choose` as well.
    func goToSupervisor() {
        closeOverallForAGroup()
        onGoToSupervisor()
    }
    var onGoToSupervisor: () -> Void = {}
    /// Bring the tab of terminal `id` forward with the keyboard: where a
    /// supervisor being started is waiting for the person (task 1746).
    var goToTerminal: (String) -> Void = { _ in }

    /// Sends what the person does about a group. Handed in by whoever has
    /// the core (`ControlRoomController`); without it nothing is done and
    /// the person is told so.
    var perform: (ControlRoomActions.Act) throws -> Void = { _ in
        throw ControlRoomActions.Refusal(name: "NoCore")
    }
    /// **The core accepted a rename: `(old, new)`** (task 3070). The chat
    /// page's container carries a group's reading place with its name, and a
    /// name is a group's identity (`GroupRename.zig`), so it has to be told
    /// when that identity moves. Via a closure because the container lives on
    /// the side with real terminals, which this file is compiled without.
    var onGroupRenamed: ((String, String) -> Void)?
    /// Why the last "start a supervisor" was not done, and for which
    /// group: said on the right-hand side, under the button, until they
    /// try again or look at another group.
    @Published private(set) var startRefusal: (group: String, message: String)?
    /// A group the person has just made, until the core lists it.
    /// Also a group the person has just renamed, by its new name.
    var madeGroup: String?
    /// Why the last "Fix" was not done, and on which row: said beside the
    /// button until it is pressed again or the card stops offering it.
    @Published private(set) var fixRefusal: (row: String, message: String)?

    // MARK: The row's menu (task 1660; `ControlRoomModel+RowMenu.swift`)

    /// The row whose name is a field, what is in it, and why that would
    /// be refused; nil when no row is being renamed.
    @Published var renaming: ControlRoomRowMenuState.Renaming?
    /// The group whose note is open in the panel at the right; nil when
    /// the panel is not there.
    @Published var noteEditing: ControlRoomRowMenuState.NoteEditing?
    /// The line under a row once its supervisor was asked something, or a
    /// menu item was refused, by row.
    @Published var rowLines: [String: ControlRoomRowMenuState.RowLine] = [:]
    /// Whether "Archived" at the bottom of the list is open.
    @Published var archivedOpen = false
    /// Where a group's records are shown, a terminal's id copied, and the
    /// two questions asked. Handed in, so the rest runs without AppKit's
    /// side effects (tests replace them).
    var effects = ControlRoomRowMenuState.Effects.system
    /// What the group's "Project ›" menu, the banner and the question ask
    /// the app to do (task 1713); nil, and nothing about projects is
    /// offered.
    weak var projectHands: ControlRoomProjectHands?

    /// Make a group by the name the person typed. Returns what to tell
    /// them when it was not made; nil when it was -- and then it is
    /// selected as soon as the core lists it.
    /// The person said OK to the first sweep of old records.
    func agreeToRetention() {
        try? perform(.retentionAgree)
    }

    func newGroup(named name: String) -> String? {
        do {
            try perform(.newGroup(name: name))
        } catch let refusal as ControlRoomActions.Refusal {
            return refusal.message
        } catch {
            return ControlRoomActions.Refusal(name: "Refused").message
        }
        // The core trims what was typed and makes nothing else of it.
        madeGroup = name.trimmingCharacters(in: .whitespacesAndNewlines)
        selectMadeGroup()
        return nil
    }

    private func selectMadeGroup() {
        guard let made = ControlRoomRules.madeGroupToSelect(madeGroup, in: list?.rows ?? []) else { return }
        madeGroup = nil
        choose(made)
    }

    /// "Fix" on a card that reads "Failed" (task 1560): the core tells the
    /// card's supervisor, and the next list greys the button. A refusal is
    /// kept beside it, and the button stays to be pressed again.
    func fix(_ row: ControlRoomList.Row) {
        guard let act = ControlRoomActions.fix(row) else { return }
        do {
            try perform(act)
            fixRefusal = nil
        } catch let refusal as ControlRoomActions.Refusal {
            fixRefusal = (row.id, refusal.message)
        } catch {
            fixRefusal = (row.id, ControlRoomActions.Refusal(name: "Refused").message)
        }
    }

    /// "Let the control room take over?" on `group`'s supervisor (task
    /// 1635): ask the core's question, and on yes, ask the core to do it.
    /// What becomes of it arrives in the next list; a refusal is said at
    /// once, in a second sheet, because there is nowhere on the bar to keep
    /// it.
    func takeOver(group: String, question: String) {
        let ask = NSAlert()
        ask.messageText = String(localized: "Let the control room take over?",
                                 comment: "总控台：手动启动的总管，标题条上的按钮")
        ask.informativeText = question
        ask.addButton(withTitle: String(localized: "Take Over", comment: "总控台：确认接管手动启动的总管"))
        let cancel = ask.addButton(withTitle: String(localized: "Cancel", comment: "总控台：确认接管手动启动的总管时取消"))
        // Escape is bound to an English "Cancel" only; say it here.
        cancel.keyEquivalent = "\u{1b}"
        guard ask.runModal() == .alertFirstButtonReturn else { return }
        do {
            try perform(.takeOver(group: group))
        } catch let refusal as ControlRoomActions.Refusal {
            let told = NSAlert()
            told.messageText = refusal.message
            told.runModal()
        } catch {
            let told = NSAlert()
            told.messageText = ControlRoomActions.Refusal(name: "Refused").message
            told.runModal()
        }
    }

    /// Start a supervisor for `group`. A nil role or directory is the one
    /// the core named. What becomes of it arrives in the next list; a
    /// refusal is kept to be shown.
    func startSupervisor(for group: String, role: String?, cwd: String?,
                         session: ControlRoomStartChoice.Session? = nil, cli: String? = nil) {
        do {
            try perform(.startSupervisor(group: group, role: role, cwd: cwd, session: session, cli: cli))
            startRefusal = nil
        } catch let refusal as ControlRoomActions.Refusal {
            startRefusal = (group, refusal.message)
        } catch {
            startRefusal = (group, ControlRoomActions.Refusal(name: "Refused").message)
        }
    }

    private var listening: AnyCancellable?

    /// `showing` answers which tab is in front in the control room's own
    /// window, as the core spells it; it decides only which glyph breathes.
    init(feed: ControlRoomFeed, selection: String? = nil, showing: @escaping () -> String? = { nil }) {
        self.selection = selection
        listening = feed.listen { [weak self] snapshot in
            guard let self else { return }
            let next = ControlRoomList(snapshot: snapshot, showing: showing())
            self.list = next
            // An ask being tried again may have gone in, or been given up on.
            self.followAsks(in: next)
            // A refusal is about a button that is there to press again;
            // once the card stops offering it, there is nothing to say.
            if let refused = self.fixRefusal,
               next.rows.first(where: { $0.id == refused.row })?.fix != .offered {
                self.fixRefusal = nil
            }
            // A group that is no longer listed cannot stay selected.
            let kept = ControlRoomRules.restoredSelection(self.selection, in: next.rows)
            let start = ControlRoomRules.selection(
                current: kept, opening: !self.hasOpened, openOn: snapshot.open_on)
            self.hasOpened = true
            if !start.isThePersons { self.selectionIsThePersons = false }
            if self.selection != start.id { self.selection = start.id }
            // **The overall view is not touched here.** A snapshot the list
            // caused by itself is not a person asking for a group, and the
            // one place where it is known that a person did is `choose`
            // (task 2149, slice 2).
            self.selectMadeGroup()
        }
    }
}

/// The right-hand side of the control room, which holds the selected
/// group's supervisor: its real terminal, lent by the tab it lives in and
/// given back afterwards (`control-room.md`, 7.3).
///
/// **Only the holding is here.** Which terminal, when it comes and when it
/// goes back is `ControlRoomLending`; taking its view out of its own tab
/// and putting it back is `ControlRoomController` with `ControlRoomLender`.
protocol ControlRoomDetailHosting: AnyObject {
    /// The group whose pane is being shown; nil when the side is empty.
    var hostedGroup: String? { get }

    /// Show `view` as the pane of `group`. Whatever was shown before is
    /// handed back through the return value, for the caller to return to
    /// its owner: this never drops a view it was lent.
    @discardableResult
    func host(_ view: NSView, for group: String) -> NSView?

    /// Stop showing the pane and hand it back; nil when there was none.
    @discardableResult
    func giveBack() -> NSView?
}

/// The container on the right.
final class ControlRoomDetailContainer: NSView, ControlRoomDetailHosting {
    private(set) var hostedGroup: String?
    private var hosted: NSView?

    /// The terminal sits inside the supervisor's frame with its corners
    /// rounded (`ControlRoomSupervisorFrame`). Rounded here, on the layer
    /// that holds the terminal's own, because that is what clips it.
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = CGFloat(ControlRoomLook.Radius.supervisorInner)
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported for this view")
    }

    @discardableResult
    func host(_ view: NSView, for group: String) -> NSView? {
        let previous = giveBack()
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        hosted = view
        hostedGroup = group
        coverWithHighlight(view)
        return previous
    }

    /// `terminal_highlight` on a terminal lent here (task 1689): the edge
    /// and the card over it, as its own pane would have them. Laid over the
    /// terminal and never in the way of a click.
    private var highlightCover: NSView?

    private func coverWithHighlight(_ view: NSView) {
        highlightCover?.removeFromSuperview()
        highlightCover = nil
        guard view is Ghostty.SurfaceView else { return }
        let cover = PolterHighlightCover(rootView: PolterHighlightPaneOverlay(of: view))
        cover.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cover, positioned: .above, relativeTo: view)
        NSLayoutConstraint.activate([
            cover.topAnchor.constraint(equalTo: topAnchor),
            cover.bottomAnchor.constraint(equalTo: bottomAnchor),
            cover.leadingAnchor.constraint(equalTo: leadingAnchor),
            cover.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        highlightCover = cover
    }

    @discardableResult
    func giveBack() -> NSView? {
        guard let view = hosted else { return nil }
        highlightCover?.removeFromSuperview()
        highlightCover = nil
        view.removeFromSuperview()
        hosted = nil
        hostedGroup = nil
        return view
    }
}
