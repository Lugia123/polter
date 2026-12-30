import Combine
import SwiftUI

/// The task page's answer for one group (task 2015, Q9; API.md §2.2):
/// asked when the page comes in front, when the core says the control room
/// changed, and when a task is opened or shut or the closed ones are listed
/// or folded. **Never on a timer.**
final class ControlRoomTasksFeed: ObservableObject {
    typealias Tasks = ControlRoomTasks

    @Published private(set) var answer: Tasks.Answer?
    /// The task the arrow keys are on, and the one whose detail is open:
    /// **two things** (group seq 290: with one flag for "the selected one is
    /// open", ↓ carried the opening to the next task and Return then shut
    /// it, while the screen still showed the first one open).
    @Published var selected: UInt64?
    @Published var openTask: UInt64?
    @Published var closed = false
    /// What is typed in the filter box: "" while it is open and empty, nil
    /// with no box (#2083). **The core filters**: it goes in the request.
    @Published private(set) var filter: String?
    /// Which way the arrow keys last went, for keeping a line's room past
    /// the selected one in sight (#2083); nil after a press or Return.
    private(set) var movedDown: Bool?
    /// Counts the times the selected task is to be brought back into sight
    /// though it did not change: the filter cleared, the list back whole
    /// (round 6, F5: it was left at the top, the selected one off screen).
    @Published private(set) var reveal = 0

    private var group: String?
    private var said: String?
    /// What the last answer lacked, as last said.
    private var saidMissing: [String] = []
    /// The open task's channel, every page read so far (#3500). The merge
    /// -- a duplicate at a page boundary, an older page in front, a stale
    /// page for another task -- is `Tasks.ChannelPages`, tested without a
    /// feed.
    private var channelPages = Tasks.ChannelPages()
    /// The cursor of the older page asked for: **one shot**, cleared when
    /// the answer comes back.
    private var channelBefore: UInt64?
    /// How many messages one answer asks for.
    static let channelPage = 30
    let source: ControlRoomPageSource

    init(source: ControlRoomPageSource) {
        self.source = source
    }

    func show(group: String) {
        if self.group != group {
            self.group = group
            answer = nil
            selected = nil
            openTask = nil
            closed = false
            filter = nil
            channelPages.reset(to: nil)
            channelBefore = nil
        }
        fetch()
    }

    /// f: the box opens, empty, and the page is asked with it.
    func openFilter() {
        if filter == nil { filter = "" }
        fetch()
    }

    /// The box's words changed: asked again with them.
    func setFilter(_ text: String) {
        // **Not once the box is shut** (round 6, F5: Esc took two presses):
        // the field, going away, writes its words back -- "" -- and that
        // opened the box again.
        guard filter != nil, filter != text else { return }
        filter = text
        fetch()
        // The list the words leave is shorter: the selected one is brought
        // back into sight with it (round 7b, b2').
        reveal += 1
    }

    /// Esc: the box goes, and what it found with it.
    func clearFilter() {
        guard filter != nil else { return }
        filter = nil
        Ghostty.logger.notice("control room: task page: filter cleared")
        fetch()
        reveal += 1
    }

    /// A press on a task: selected and opened, or shut when pressed again.
    func press(_ id: UInt64) {
        movedDown = nil
        (selected, openTask) = Tasks.afterPress(id, open: openTask)
        Ghostty.logger.notice("control room: task page: task #\(id) \(self.openTask == id ? "opened" : "shut", privacy: .public)")
        fetch()
    }

    func toggleClosed() {
        closed.toggle()
        Ghostty.logger.notice("control room: task page: closed tasks \(self.closed ? "listed" : "folded", privacy: .public)")
        fetch()
    }

    func step(down: Bool) {
        guard let a = answer else { return }
        movedDown = down
        selected = Tasks.step(a, from: selected, down: down)
        fetch()
    }

    /// Return: on the selected task -- the first when none is -- opened
    /// (any other shut) when it is not, shut when it is
    /// (`ControlRoomTasks.afterReturn`). The line says what was done to
    /// which.
    func toggleOpen() {
        guard let a = answer else { return }
        movedDown = nil
        (selected, openTask) = Tasks.afterReturn(selected: selected, open: openTask, first: Tasks.step(a, from: nil, down: true))
        if let s = selected {
            Ghostty.logger.notice("control room: task page: Return: task #\(s) \(self.openTask == s ? "opened" : "shut", privacy: .public)")
        }
        fetch()
    }

    /// A related task's chip: it is selected and opened. A filter that
    /// would hide it is cleared, and a closed one is listed, so the open
    /// task is on the page that is asked for.
    func openRelated(_ id: UInt64, state: String) {
        guard id != openTask else { return }
        if filter != nil {
            filter = nil
            Ghostty.logger.notice("control room: task page: filter cleared to open related #\(id, privacy: .public)")
        }
        if state != "open" { closed = true }
        selected = id
        openTask = id
        fetch()
    }

    /// One more page of the open task's channel, from its oldest message
    /// already read (#3500).
    func channelOlder() {
        guard let a = answer, let open = openTask,
              let detail = (a.open.first { $0.id == open } ?? a.closed.first { $0.id == open })?.detail,
              detail.record_v2, channelPages.more, let seq = channelPages.oldest
        else { return }
        channelBefore = seq
        fetch()
    }

    /// Keep the page of the open task's channel the answer carried. The
    /// merge is `Tasks.ChannelPages`; this only says which task the answer
    /// was asked for, so a page that comes back after the person opened
    /// another task is dropped.
    private func mergeChannel(_ a: inout Tasks.Answer, requested: UInt64?, older: Bool) {
        guard let open = openTask, requested == open else { return }
        func merge(_ task: inout Tasks.Task) {
            guard var d = task.detail, d.record_v2 else { return }
            channelPages.merge(task: requested, visible: d.channel_visible,
                               page: d.channel, pageMore: d.channel_more, older: older)
            d.channel = channelPages.entries
            d.channel_more = channelPages.more
            task.detail = d
        }
        if let i = a.open.firstIndex(where: { $0.id == open }) {
            merge(&a.open[i])
        } else if let i = a.closed.firstIndex(where: { $0.id == open }) {
            merge(&a.closed[i])
        }
    }

    func fetch() {
        guard let group else { return }
        // A different task open: its channel starts at its newest page.
        channelPages.reset(to: openTask)
        // Which task this answer will be for: a page that comes back after
        // a switch is dropped by the merge.
        let requested = openTask
        let request = Tasks.request(group: group, openTask: openTask, closed: closed, filter: filter, selected: selected,
                                    channelBefore: channelBefore,
                                    channelLimit: channelBefore == nil ? nil : UInt64(Self.channelPage))
        let result = source.ask(request).flatMap { text -> Result<Tasks.Answer, ControlRoomPageSource.Failure> in
            do { return .success(try Tasks.decode(Data(text.utf8))) } catch { return .failure(.unreadable("\(error)")) }
        }
        switch result {
        case .success(var a) where a.group == group:
            // The channel page, merged with the ones already read; the
            // cursor is one shot, so an ordinary refresh asks for the
            // newest page again.
            let older = channelBefore != nil
            channelBefore = nil
            mergeChannel(&a, requested: requested, older: older)
            let was = selected
            // A task the core no longer has is neither selected nor open;
            // while filtering, the first it found is (#2083).
            if let s = selected, !a.inOrder.contains(where: { $0.id == s }) { selected = nil }
            if filter != nil && selected == nil { selected = a.inOrder.first?.id }
            // **And the list goes to it** (round 7b, b2'): the list follows
            // the selected one, always -- next turn, by the item's own id,
            // as after Esc (`reveal`).
            if filter != nil && selected != was { reveal += 1 }
            if let o = openTask, !a.inOrder.contains(where: { $0.id == o }) { openTask = nil }
            // **Only when it differs** (#2082): every snapshot asks again,
            // and a page told its answer changed works every line out anew.
            if answer != a { answer = a }
            said = nil
            // What the core left out, said when it changes (group seq 309).
            if a.missing != saidMissing {
                if !a.missing.isEmpty {
                    Ghostty.logger.notice("control room: task page of \(group, privacy: .public): the answer is missing \(ControlRoomAnswerReader.words(a.missing), privacy: .public); those are not drawn")
                }
                saidMissing = a.missing
            }
        case .success:
            break
        case let .failure(why):
            let words = "\(why)"
            if said != words {
                said = words
                Ghostty.logger.notice("control room: task page of \(group, privacy: .public): no answer (\(words, privacy: .public))")
            }
        }
    }
}

/// The task page (the design's v9 `main-tasks`, without its Stats and Files
/// tabs): the goal, the columns' heading, the open tasks -- the open one on
/// a pane of glass with its wording, its history and what the group said
/// of it -- the closed ones folded under a line, and the keys at the
/// bottom. Every word is the core's; every length is `task_page`'s.
struct ControlRoomTasksPage: View {
    typealias Look = ControlRoomLook
    typealias Tasks = ControlRoomTasks
    typealias Metrics = Look.TaskPage

    var group: String
    /// **Not observed** (#2082): the body draws nothing of the model's,
    /// and observed, every change the model publishes -- a snapshot, the
    /// lent terminal, a row's line -- worked the whole page out again,
    /// all of it, in the middle of a scroll. The page has what it wants of
    /// the model by `onReceive` and the page source.
    let model: ControlRoomModel
    @StateObject private var feed: ControlRoomTasksFeed
    @FocusState private var hasKeyboard: Bool
    @FocusState private var filterHasKeyboard: Bool
    @State private var webPending: ControlRoomWebDebugger.Pending?
    @State private var webStatus: UInt32 = 0
    @State private var webChoice: ControlRoomWebDebugger.Pending.Candidate?

    @Environment(\.colorScheme) private var scheme

    /// `feed` is for a test that drives the page as the keys would (the
    /// render test of #2083); the app leaves it out.
    init(group: String, model: ControlRoomModel, feed: ControlRoomTasksFeed? = nil) {
        self.group = group
        self.model = model
        _feed = StateObject(wrappedValue: feed ?? ControlRoomTasksFeed(source: model.pageSource))
    }

    @MainActor
    private func refreshWebDebugger() {
        let web = feed.source.webDebugger
        webStatus = web?.status() ?? 0
        let pending = webStatus == 0 ? web?.pending() : nil
        if pending != webPending {
            webChoice = nil
            webPending = pending
        }
    }

    @MainActor
    @ViewBuilder
    private var webDebuggerControls: some View {
        if let web = feed.source.webDebugger {
            if let pending = webPending {
                VStack(alignment: .leading) {
                    Text("Share only the current page’s error count with the selected task session.")
                    HStack {
                        Menu("Choose Task Session") {
                            ForEach(pending.candidates) { candidate in
                                Button(candidate.label) { webChoice = candidate }
                            }
                        }
                        Button("Decline", role: .cancel) {
                            web.revoke(pending.request_id)
                            refreshWebDebugger()
                        }
                    }
                    if let candidate = webChoice {
                        Text(candidate.label)
                        Button("Share Error Count") {
                            web.confirm(pending.request_id, candidate: candidate.id)
                            webChoice = nil
                            refreshWebDebugger()
                        }
                    }
                }
                .padding(.horizontal, CGFloat(Metrics.padX))
            } else if let approved = web.approved, webStatus == 2 || webStatus == 3 {
                HStack {
                    if webStatus == 3 {
                        Text("Sharing page error count")
                    } else {
                        Text("Waiting to start sharing")
                    }
                    Button("Stop Sharing") {
                        web.revoke(approved)
                        refreshWebDebugger()
                    }
                }
                .padding(.horizontal, CGFloat(Metrics.padX))
            }
        }
    }

    /// What `scrollTo` finds a task's line by: **its `ForEach` identity,
    /// the task's id itself** -- which a lazy list finds before the item is
    /// made. Not a `.id` of our own (v4 hung one on each branch of an
    /// open-or-not item; the two branches then shared an identity, and
    /// opening a task drew nothing new: r6c).
    static func rowID(_ id: UInt64) -> UInt64 { id }
    /// The heading's and the closed tasks' line's.
    static let headID = "task-head"
    static let closedLineID = "task-closed-line"

    var body: some View {
        let theme = Look.theme(scheme)
        GeometryReader { proxy in
            let width = max(proxy.size.width - 2 * CGFloat(Metrics.padX), 0)
            // The goal and the filter box stay at the top; the heading, the
            // tasks and the closed ones' line scroll; **the keys have a
            // strip of their own under the list** (#2083, plan A: they lay
            // over the tasks), so no task is ever under them.
            VStack(alignment: .leading, spacing: 0) {
                if let a = feed.answer {
                    goal(a, width: width, theme: theme)
                        .padding(.horizontal, CGFloat(Metrics.padX))
                    if feed.filter != nil {
                        filterBox(a.filter, width: width, theme: theme)
                            .padding(.horizontal, CGFloat(Metrics.padX))
                    }
                }
                if let selection = feed.source.webHostSelection {
                    ControlRoomWebHostChoice(selection: selection)
                        .padding(.horizontal, CGFloat(Metrics.padX))
                }
                webDebuggerControls
                if let dom = feed.source.domDebugger {
                    ControlRoomBrowserConsentControls(debugger: dom, executionControl: false)
                        .padding(.horizontal, CGFloat(Metrics.padX))
                }
                if let attach = feed.source.attachDebugger {
                    ControlRoomBrowserConsentControls(debugger: attach, executionControl: true)
                        .padding(.horizontal, CGFloat(Metrics.padX))
                }
                ScrollViewReader { scroller in
                    ControlRoomScrollFades(ground: theme.terminalBackground.color, fade: CGFloat(Metrics.edgeFade)) {
                        if let a = feed.answer {
                            list(a, width: width, theme: theme)
                                .padding(.horizontal, CGFloat(Metrics.padX))
                        }
                    }
                    // **A line's room past the selected task stays in
                    // sight** (#2083): the one beyond it the way the keys
                    // went is brought in, by as little as it takes; at the
                    // ends, the heading or the closed tasks' line.
                    .onChange(of: feed.selected) { id in
                        guard let id, let a = feed.answer else { return }
                        guard let down = feed.movedDown else { return scroller.scrollTo(Self.rowID(id)) }
                        let beyond = Tasks.step(a, from: id, down: down)
                        if let beyond, beyond != id {
                            scroller.scrollTo(Self.rowID(beyond))
                        } else {
                            if !down {
                                scroller.scrollTo(Self.headID)
                            } else if a.closed_title == nil {
                                scroller.scrollTo(Self.rowID(id))
                            } else {
                                scroller.scrollTo(Self.closedLineID)
                            }
                        }
                    }
                    // In the middle: a line's room or more either side.
                    //
                    // **Next turn, by the list item's own identity** (r6b:
                    // with the selected one open, the list stayed at its
                    // top). The id was on the task's line inside the open
                    // one's glass, which a lazy list cannot find while that
                    // item is not made; and asked in the same turn as the
                    // new answer, the list had not taken it in yet. Now the
                    // `ForEach` identity is what is asked for (`rowID`). An
                    // open one goes to the top -- its line, with its detail
                    // under it, which may be taller than the page -- any
                    // other to the middle.
                    .onChange(of: feed.reveal) { _ in
                        guard let id = feed.selected else { return }
                        let open = feed.answer?.open.contains { $0.id == id && $0.detail != nil } ?? false
                        // **Then once more, a moment later** (r6d: Esc with
                        // the selected one open left the top ~170pt blank
                        // until a scroll, and then its line was above the
                        // top). A lazy list guesses the height of the lines
                        // it has not made, and the first jump lands by that
                        // guess; once the lines round it are made, the line
                        // is asked for again -- as the scroll that mended
                        // it did by hand.
                        let anchor: UnitPoint = open ? .top : .center
                        DispatchQueue.main.async { scroller.scrollTo(Self.rowID(id), anchor: anchor) }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { scroller.scrollTo(Self.rowID(id), anchor: anchor) }
                    }
                }
                if let a = feed.answer {
                    bar(a, theme: theme)
                        .frame(width: proxy.size.width, height: CGFloat(Metrics.barHeight))
                }
            }
        }
        .clipped()
        .background(theme.terminalBackground.color)
        .font(.system(size: CGFloat(Look.Font.body)))
        // The keys are the page's once the person has pressed on it.
        .taskPageFocus()
        .focused($hasKeyboard)
        .onMoveCommand { direction in
            switch direction {
            case .up: feed.step(down: false)
            case .down: feed.step(down: true)
            default: break
            }
        }
        // Return is not taken here: the window's content view takes it
        // first, while the page has the keyboard (`returnIsThePages`).
        .onChange(of: hasKeyboard) { has in
            model.taskPageReturn = has ? { [feed] in feed.toggleOpen() } : nil
        }
        .onDisappear { model.taskPageReturn = nil }
        .backport.onKeyPress("c") { _ in
            guard hasKeyboard else { return .ignored }
            feed.toggleClosed()
            return .handled
        }
        .backport.onKeyPress("f") { _ in
            guard hasKeyboard else { return .ignored }
            feed.openFilter()
            filterHasKeyboard = true
            return .handled
        }
        .onExitCommand { closeFilter() }
        .onAppear {
            feed.show(group: group)
            refreshWebDebugger()
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            refreshWebDebugger()
        }
        .onChange(of: group) { feed.show(group: $0) }
        // A task may have moved: asked again (API.md §2.2).
        .onReceive(model.$list.dropFirst()) { _ in feed.fetch() }
    }

    /// Esc: the filter box goes, and the keys come back to the page.
    private func closeFilter() {
        guard feed.filter != nil else { return }
        feed.clearFilter()
        hasKeyboard = true
    }

    /// The goal a line at a time, two rows at most (#2060); a second row
    /// makes it a line taller, as on Windows.
    private func goal(_ a: Tasks.Answer, width: CGFloat, theme: Look.Theme) -> some View {
        let face = SafeFace(size: CGFloat(Look.Font.body))
        let goalShown = Tasks.goalRows(a.goal_lines, width: width) { SafeTextMeasure.width($0, in: face) }
        let pad = CGFloat(Metrics.goalHeight - Metrics.bodyLineHeight) / 2
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(goalShown.enumerated()), id: \.offset) { _, row in
                Text(row)
                    .foregroundStyle(theme.textSecondary.color)
                    .lineLimit(1)
                    .frame(width: width, height: CGFloat(Metrics.bodyLineHeight), alignment: .leading)
            }
        }
        .padding(.vertical, pad)
        .frame(width: width, height: CGFloat(Metrics.goalHeight) + CGFloat(max(goalShown.count - 1, 0)) * CGFloat(Metrics.bodyLineHeight),
               alignment: .topLeading)
    }

    /// The filter box under the goal (#2083), the keys in it: what it says
    /// while empty, what was typed, how many it found, and the key that
    /// clears it -- every word the core's (`filter`), asked again at each
    /// change. Drawn as the group list's name field is.
    private func filterBox(_ f: Tasks.Filter?, width: CGFloat, theme: Look.Theme) -> some View {
        let shape = RoundedRectangle(cornerRadius: CGFloat(Look.Radius.row), style: .continuous)
        let typed = Binding(get: { feed.filter ?? "" }, set: { feed.setFilter($0) })
        return HStack(spacing: CGFloat(Metrics.filterGap)) {
            HStack(spacing: CGFloat(Metrics.filterGap)) {
                TextField(f?.prompt ?? "", text: typed)
                    .textFieldStyle(.plain)
                    .focused($filterHasKeyboard)
                    .onSubmit { feed.toggleOpen() }
                    .onExitCommand { closeFilter() }
                    // The arrow keys still go through what it found.
                    .backport.onKeyPress(.upArrow) { _ in feed.step(down: false); return .handled }
                    .backport.onKeyPress(.downArrow) { _ in feed.step(down: true); return .handled }
                if let count = f?.count {
                    Text(count).foregroundStyle(theme.textSecondary.color).monospacedDigit().fixedSize()
                }
            }
            .padding(.horizontal, CGFloat(Metrics.filterPadX))
            .frame(height: CGFloat(Metrics.rowHeight))
            .background(shape.strokeBorder(theme.attentionText.color, lineWidth: CGFloat(Look.Line.hairline)))
            if let clear = f?.clear {
                keyed(clear, words: theme.textSecondary, theme: theme)
                    .contentShape(Rectangle())
                    .onTapGesture { closeFilter() }
            }
        }
        .frame(width: width)
        .padding(.top, CGFloat(Metrics.filterTop))
        .padding(.bottom, CGFloat(Metrics.filterBottom))
    }

    private func list(_ a: Tasks.Answer, width: CGFloat, theme: Look.Theme) -> some View {
        let cols = Tasks.columns(width: width)
        let lines = a.inOrder
        let keys = hasKeyboard || filterHasKeyboard
        // A hairline over a line, but not round the glass, the selected
        // task's chip or the first closed one (the design's `.trow::before`).
        func ruled(_ i: Int, closed: Bool) -> Bool {
            let at = closed ? a.open.count + i : i
            guard i > 0, lines[at - 1].detail == nil, lines[at].detail == nil else { return false }
            return feed.selected != lines[at].id && feed.selected != lines[at - 1].id
        }
        // **Lazy** (#2082): a line is made when it comes into sight, so a
        // scroll step, or a new answer, costs the lines on the screen and
        // not every line of a list hundreds long.
        return LazyVStack(alignment: .leading, spacing: 0) {
            // From the left, as each line is: the cells are placed by
            // offset, which does not size the stack, and centred it was
            // as far right as the line was wider than its widest cell
            // (0x373c, group seq 261: 214.5 points).
            head(a.head, cols: cols, theme: theme)
                .frame(width: width, height: CGFloat(Metrics.rowHeight), alignment: .topLeading)
                .overlay(alignment: .bottom) { rule(theme) }
                .id(Self.headID)
            if let m = a.no_match {
                VStack(alignment: .leading, spacing: CGFloat(Metrics.noMatchGap)) {
                    Text(m.title).fontWeight(.semibold).foregroundStyle(theme.text.color)
                    Text(m.detail).foregroundStyle(theme.textSecondary.color)
                }
                .padding(.top, CGFloat(Metrics.noMatchTop))
                .padding(.horizontal, CGFloat(Metrics.rowPadX))
                .frame(width: width, alignment: .leading)
            }
            ForEach(Array(a.open.enumerated()), id: \.element.id) { i, task in
                if let detail = task.detail {
                    VStack(alignment: .leading, spacing: 0) {
                        line(task, cols: cols, width: width, closed: false, keys: keys, theme: theme)
                        ControlRoomTaskDetail(detail: detail, width: width, theme: theme,
                                              openRelated: { feed.openRelated($0, state: $1) },
                                              channelOlder: { feed.channelOlder() })
                    }
                    .background(RoundedRectangle(cornerRadius: CGFloat(Metrics.detailRadiusMac), style: .continuous)
                        .fill(theme.perfCard.color))
                    .overlay(RoundedRectangle(cornerRadius: CGFloat(Metrics.detailRadiusMac), style: .continuous)
                        .strokeBorder(theme.perfCardEdge.color, lineWidth: CGFloat(Look.Line.hairline)))
                    .padding(.vertical, CGFloat(Metrics.detailMarginY))
                } else {
                    line(task, cols: cols, width: width, closed: false, keys: keys, theme: theme)
                        .overlay(alignment: .top) { if ruled(i, closed: false) { rule(theme) } }
                }
            }
            if let title = a.closed_title {
                ControlRoomTaskClosedLine(title: title, key: a.closed_key, width: width, theme: theme) {
                    hasKeyboard = true
                    feed.toggleClosed()
                }
                .padding(.top, CGFloat(Metrics.closedTop))
                .id(Self.closedLineID)
            }
            ForEach(Array(a.closed.enumerated()), id: \.element.id) { i, task in
                // A closed task's detail is shown too (task 3500): the
                // close conclusion is part of what the person came to
                // read, and the core attaches `detail` to a closed row
                // asked for, as it does for an open one.
                if let detail = task.detail {
                    VStack(alignment: .leading, spacing: 0) {
                        line(task, cols: cols, width: width, closed: true, keys: keys, theme: theme)
                        ControlRoomTaskDetail(detail: detail, width: width, theme: theme,
                                              openRelated: { feed.openRelated($0, state: $1) },
                                              channelOlder: { feed.channelOlder() })
                    }
                    .background(RoundedRectangle(cornerRadius: CGFloat(Metrics.detailRadiusMac), style: .continuous)
                        .fill(theme.perfCard.color))
                    .overlay(RoundedRectangle(cornerRadius: CGFloat(Metrics.detailRadiusMac), style: .continuous)
                        .strokeBorder(theme.perfCardEdge.color, lineWidth: CGFloat(Look.Line.hairline)))
                    .padding(.vertical, CGFloat(Metrics.detailMarginY))
                } else {
                    line(task, cols: cols, width: width, closed: true, keys: keys, theme: theme)
                        .overlay(alignment: .top) { if ruled(i, closed: true) { rule(theme) } }
                }
            }
        }
    }

    private func rule(_ theme: Look.Theme) -> some View {
        theme.stackTabSeparator.color.frame(height: CGFloat(Look.Line.hairline))
    }

    private func head(_ h: Tasks.Head, cols: [(x: CGFloat, width: CGFloat)], theme: Look.Theme) -> some View {
        ZStack(alignment: .topLeading) {
            cell(h.id, cols[1], .leading)
            cell(h.state, cols[2], .leading)
            cell(h.title, cols[3], .leading)
            cell(h.owner, cols[4], .leading)
            // None when the page is too narrow for it (`columns`).
            if cols[5].width > 0 { cell(h.idle, cols[5], .trailing) }
        }
        .foregroundStyle(theme.textSecondary.color)
    }

    private func cell(_ text: String, _ col: (x: CGFloat, width: CGFloat), _ align: Alignment) -> some View {
        cell(Text(text), col, align)
    }

    private func cell(_ text: Text, _ col: (x: CGFloat, width: CGFloat), _ align: Alignment) -> some View {
        text
            .lineLimit(1).truncationMode(.tail)
            .frame(width: col.width, height: CGFloat(Metrics.rowHeight), alignment: align)
            .offset(x: col.x)
    }

    /// A task's title: as it is, or -- filtering -- in the core's pieces,
    /// those it found bold on a ground of their own (#2083).
    private func title(_ task: Tasks.Task, weight: Font.Weight, theme: Look.Theme) -> Text {
        guard let parts = task.title_parts else { return Text(task.title).fontWeight(weight) }
        var out = AttributedString()
        for p in parts {
            var piece = AttributedString(p.text)
            if p.hit {
                piece.font = .system(size: CGFloat(Look.Font.body), weight: .semibold)
                piece.backgroundColor = theme.taskHit.color
            } else {
                piece.font = .system(size: CGFloat(Look.Font.body), weight: weight)
            }
            out += piece
        }
        return Text(out)
    }

    /// One task's line: bold when it is the open one, faint when closed,
    /// the chip and its bar when the arrow keys are on it.
    private func line(_ task: Tasks.Task, cols: [(x: CGFloat, width: CGFloat)], width: CGFloat, closed: Bool, keys: Bool, theme: Look.Theme) -> some View {
        let main = closed ? theme.textTertiary : theme.text
        let side = closed ? theme.textTertiary : (task.bold ? theme.text : theme.textSecondary)
        let weight: Font.Weight = task.bold ? .semibold : .regular
        return ZStack(alignment: .topLeading) {
            ControlRoomTaskGround(selected: feed.selected == task.id, keys: keys, width: width, theme: theme)
            // None when the core named no glyph this build knows.
            if let glyph = task.glyph {
                Image(systemName: Tasks.symbol(glyph))
                    .font(.system(size: CGFloat(Look.Side.glyph) - 2))
                    .foregroundStyle(Tasks.color(glyph, theme: theme).color)
                    // In the middle of its column (0x4881 found the Windows
                    // host's at the column's left, group seq 221).
                    .frame(width: cols[0].width, height: CGFloat(Metrics.rowHeight))
                    .offset(x: cols[0].x)
            }
            cell("#\(task.id)", cols[1], .leading).font(.system(size: CGFloat(Look.Font.body), weight: weight, design: .monospaced))
                .foregroundStyle(side.color)
            cell(task.state, cols[2], .leading).fontWeight(weight).foregroundStyle(main.color)
            cell(title(task, weight: weight, theme: theme), cols[3], .leading).foregroundStyle(main.color)
            cell(task.owner, cols[4], .leading).font(.system(size: CGFloat(Look.Font.body), weight: weight, design: .monospaced))
                .foregroundStyle(side.color)
            if cols[5].width > 0 {
                cell(task.idle, cols[5], .trailing).fontWeight(weight).foregroundStyle(side.color)
            }
        }
        .frame(width: width, height: CGFloat(Metrics.rowHeight), alignment: .topLeading)
        .contentShape(Rectangle())
        .onTapGesture { hasKeyboard = true; feed.press(task.id) }
    }

    /// A key in its cap and what it does.
    private func keyed(_ h: Tasks.Hint, words: Look.RGBA, theme: Look.Theme) -> some View {
        HStack(spacing: CGFloat(Metrics.keyGap)) {
            Text(h.key)
                .font(.system(size: CGFloat(Metrics.keyFont), design: .monospaced))
                .foregroundStyle(theme.text.color)
                .padding(.horizontal, CGFloat(Metrics.keyPadX))
                .frame(height: CGFloat(Metrics.keyHeight))
                .background(RoundedRectangle(cornerRadius: CGFloat(Metrics.keyRadius)).fill(theme.perfCardEdge.color))
            Text(h.text).foregroundStyle(words.color)
        }
        .fixedSize()
    }

    /// The keys' strip (#2083, plan A): a hairline along its top, the keys
    /// at its left -- as many as fit, the first first, since one cut in
    /// half says nothing -- and at its right, always, whether the closed
    /// ones are shown and how to change it.
    private func bar(_ a: Tasks.Answer, theme: Look.Theme) -> some View {
        HStack(spacing: CGFloat(Metrics.hintsGap)) {
            ViewThatFits(in: .horizontal) {
                ForEach((0...a.hints.count).reversed(), id: \.self) { n in
                    HStack(spacing: CGFloat(Metrics.hintsGap)) {
                        ForEach(Array(a.hints.prefix(n).enumerated()), id: \.offset) { _, h in
                            keyed(h, words: theme.textSecondary, theme: theme)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let h = a.hint_closed {
                keyed(h, words: theme.text, theme: theme)
                    .contentShape(Rectangle())
                    .onTapGesture { hasKeyboard = true; feed.toggleClosed() }
            }
        }
        .padding(.horizontal, CGFloat(Metrics.barPadX))
        // **Its height before its hairline** (round 6, F5): laid over the
        // keys' own height, the line stood on the keys' tops and the strip
        // read 30 points, its top 10 taken for the list's.
        .frame(height: CGFloat(Metrics.barHeight))
        .overlay(alignment: .top) { rule(theme) }
        .clipped()
    }
}

/// What the open task shows under its line: on the left its wording and
/// its history, on the right what the group said of it.
struct ControlRoomTaskDetail: View {
    typealias Look = ControlRoomLook
    typealias Tasks = ControlRoomTasks
    typealias Metrics = Look.TaskPage

    var detail: Tasks.Detail
    var width: CGFloat
    var theme: Look.Theme
    /// A related task's chip: open it, and whether it is closed. Supplied
    /// by the page's feed (#3500).
    var openRelated: (UInt64, String) -> Void = { _, _ in }
    /// The task channel's "older" control.
    var channelOlder: () -> Void = {}

    /// What lies between two lines of the wording so that a line is
    /// `task_page.body_line_height` tall: that less the body font's own.
    static let bodyLineSpacing: CGFloat = {
        let font = NSFont.systemFont(ofSize: CGFloat(Look.Font.body))
        return max(CGFloat(Metrics.bodyLineHeight) - (font.ascender - font.descender + font.leading), 0)
    }()

    var body: some View {
        let inner = max(width - CGFloat(Metrics.detailPadLeft + Metrics.detailPadRight), 0)
        VStack(alignment: .leading, spacing: 14) {
            if detail.squad != nil || detail.worktree != nil || detail.tokens != nil {
                topBanner(width: inner)
            }
            if detail.hasRecordV2 {
                meta(width: inner)
            }
            if !detail.hasRecordV2 {
                oldShape(width: inner)
            } else if Tasks.narrowDetail(width: inner) {
                narrowShape(width: inner)
            } else {
                wideShape(width: inner)
            }
        }
        .padding(.top, CGFloat(Metrics.detailPadTop))
        .padding(.leading, CGFloat(Metrics.detailPadLeft))
        .padding(.trailing, CGFloat(Metrics.detailPadRight))
        .padding(.bottom, CGFloat(Metrics.detailPadBottom))
    }

    /// Whose task it is, and -- for an old one -- what its record does not
    /// have. Full width, above either shape of the rest.
    @ViewBuilder
    private func meta(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !detail.creator.isEmpty {
                HStack(spacing: CGFloat(Metrics.saidHeadGap)) {
                    Text(String(localized: "Creator", comment: "任务详情：创建者那一行的标签"))
                        .foregroundStyle(theme.textSecondary.color)
                    Text(detail.creator)
                        .font(.system(size: CGFloat(Look.Font.body), weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.text.color)
                }
            }
            if detail.isLegacy {
                Text(String(localized: "Old task: no stored original or acceptance. The text below is what its records have; dispatch history and the close conclusion were not saved.",
                            comment: "任务详情：旧任务没有保存原文与验收时的说明"))
                    .foregroundStyle(theme.textTertiary.color)
                    .lineSpacing(Self.bodyLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: width, alignment: .leading)
            }
        }
        .frame(width: width, alignment: .leading)
    }

    /// One section, by the name the order lists use. **The page draws
    /// through these**, so `Tasks.narrowPlaces` and its kin are the order
    /// that is really used.
    @ViewBuilder
    private func section(_ place: Tasks.Place) -> some View {
        switch place {
        case .original: originalSection()
        case .acceptance: acceptanceSection()
        case .related: relatedSection(width: bodyWidth)
        case .dispatch: dispatchSection()
        case .timeline: timeline()
        case .channel: channelSection(width: columnWidth(place))
        case .mentions: saidSection()
        }
    }

    /// The width a section takes: the left column's in the wide shape, the
    /// whole detail in the narrow one.
    private func columnWidth(_ place: Tasks.Place) -> CGFloat {
        if Tasks.narrowDetail(width: innerWidth) { return innerWidth }
        switch place {
        case .channel, .mentions: return max(innerWidth - leftWidth - CGFloat(Metrics.detailColumnGap), 0)
        default: return leftWidth
        }
    }

    private var innerWidth: CGFloat {
        max(width - CGFloat(Metrics.detailPadLeft + Metrics.detailPadRight), 0)
    }

    private var leftWidth: CGFloat {
        max(min(CGFloat(Metrics.detailLeftWidth), (innerWidth - CGFloat(Metrics.detailColumnGap)) / 2), 0)
    }

    private var bodyWidth: CGFloat { Tasks.narrowDetail(width: innerWidth) ? innerWidth : leftWidth }

    /// A core before record v2: the page exactly as it was -- the task's
    /// words and its log, and what the group said -- but narrow, the
    /// mentions go under the history rather than a right column too narrow
    /// to draw (#3500). Nothing is called "not saved", because that core
    /// never promised it.
    private func oldShape(width: CGFloat) -> some View {
        let places = Tasks.oldPlaces(narrow: Tasks.narrowDetail(width: width))
        return HStack(alignment: .top, spacing: CGFloat(Metrics.detailColumnGap)) {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(places.left, id: \.self) { section($0) }
                    .frame(width: places.right.isEmpty ? width : leftWidth, alignment: .leading)
            }
            .frame(width: places.right.isEmpty ? width : leftWidth, alignment: .leading)
            if !places.right.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(places.right, id: \.self) { section($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Wide: the task on the left, its channel and the public mentions on
    /// the right. Narrow: one column.
    private func wideShape(width: CGFloat) -> some View {
        let left = Tasks.wideLeftPlaces(hasRelated: !detail.related.isEmpty)
        let right = Tasks.wideRightPlaces(hasChannel: detail.channel_visible != nil)
        return HStack(alignment: .top, spacing: CGFloat(Metrics.detailColumnGap)) {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(left, id: \.self) { section($0) }
            }
            .frame(width: leftWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 14) {
                ForEach(right, id: \.self) { section($0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Narrow: one column, in reading order -- the channel and the public
    /// mentions are under the task, not dropped.
    private func narrowShape(width: CGFloat) -> some View {
        let places = Tasks.narrowPlaces(hasRelated: !detail.related.isEmpty,
                                        hasChannel: detail.channel_visible != nil)
        return VStack(alignment: .leading, spacing: 14) {
            ForEach(places, id: \.self) { section($0) }
        }
        .frame(width: width, alignment: .leading)
    }

    private func bodyText(_ text: String, color: Look.RGBA) -> some View {
        Text(text)
            .foregroundStyle(color.color)
            .lineSpacing(Self.bodyLineSpacing)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func originalSection() -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading(detail.body_title)
            bodyText(detail.body, color: theme.text)
        }
    }

    private func acceptanceSection() -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading(detail.acceptance_title)
            if detail.acceptance.isEmpty {
                bodyText(Tasks.notRecorded(legacy: detail.isLegacy), color: theme.textTertiary)
            } else {
                bodyText(detail.acceptance, color: theme.text)
            }
        }
    }

    private func relatedSection(width: CGFloat) -> some View {
        let face = SafeFace(size: CGFloat(Look.Font.body))
        let rows = Tasks.relatedRows(detail.related, width: width) { SafeTextMeasure.width($0, in: face) }
        return Group {
            if !detail.related.isEmpty {
                VStack(alignment: .leading, spacing: CGFloat(Metrics.keyGap)) {
                    heading(String(localized: "Related tasks", comment: "任务详情：关联任务区块的标题"))
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: CGFloat(Metrics.keyGap)) {
                            ForEach(row) { r in
                                Text("#\(r.id) \(r.title)")
                                    .lineLimit(1).truncationMode(.tail)
                                    .foregroundStyle(theme.text.color)
                                    .padding(.horizontal, CGFloat(Metrics.keyPadX))
                                    .frame(height: CGFloat(Metrics.keyHeight))
                                    .background(RoundedRectangle(cornerRadius: CGFloat(Look.Radius.row))
                                        .fill(theme.perfCardEdge.color))
                                    .contentShape(Rectangle())
                                    .onTapGesture { openRelated(r.id, r.state) }
                            }
                        }
                    }
                }
            }
        }
    }

    private func dispatchSection() -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading(detail.dispatch_title)
            if detail.dispatches.isEmpty {
                bodyText(Tasks.noDispatchYet(legacy: detail.isLegacy), color: theme.textTertiary)
            } else {
                ForEach(Array(detail.dispatches.enumerated()), id: \.offset) { _, d in
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: CGFloat(Metrics.saidHeadGap)) {
                            Text(d.at).font(.system(size: CGFloat(Look.Font.body), design: .monospaced))
                                .foregroundStyle(theme.textSecondary.color)
                            // **From the record**: the terminal it went
                            // to, else the seat. Never the task's current
                            // owner or the sender -- an old dispatch must
                            // not change recipient when the task changes
                            // hands. No record of either is "— unknown".
                            if let to = Tasks.dispatchRecipient(seat: d.seat, target: d.target) {
                                Text(to)
                                    .font(.system(size: CGFloat(Look.Font.body), weight: .semibold, design: .monospaced))
                                    .foregroundStyle(theme.text.color)
                            } else {
                                Text("—")
                                    .font(.system(size: CGFloat(Look.Font.body), weight: .semibold, design: .monospaced))
                                    .foregroundStyle(theme.text.color)
                                Text(String(localized: "Unknown", comment: "任务详情·派单：记录里没有收件终端"))
                                    .foregroundStyle(theme.textSecondary.color)
                            }
                            Text(Tasks.sentWord(d.sent))
                                .foregroundStyle((d.sent ? theme.taskDone : theme.problemText).color)
                            if !d.sent {
                                let why = Tasks.whyWord(d.why)
                                if !why.isEmpty {
                                    Text("(\(why))").foregroundStyle(theme.textSecondary.color)
                                }
                            }
                        }
                        bodyText(d.text, color: theme.text)
                            .padding(.bottom, 8)
                    }
                }
            }
        }
    }

    /// The task channel (#3500): the channel's own messages, a page at a
    /// time, and never the public channel's mentions -- those are the
    /// section beside it.
    @ViewBuilder
    private func channelSection(width: CGFloat) -> some View {
        // An answer from a core before this key existed: nothing is drawn,
        // rather than "you cannot see it".
        if let visible = detail.channel_visible {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: CGFloat(Metrics.headingRuleGap)) {
                    Text(detail.channel_title).foregroundStyle(theme.textSecondary.color).fixedSize()
                    theme.stackTabSeparator.color.frame(height: CGFloat(Look.Line.hairline))
                    if visible {
                        // The same cap the Windows host draws
                        // (`channel_section`): `key_height` tall, the key
                        // box's padding, `radius.row`.
                        Text(detail.channel_more
                             ? String(localized: "Older", comment: "任务详情·任务频道：往前翻一页")
                             : String(localized: "Start of history", comment: "任务详情·任务频道：已经到最早"))
                            .foregroundStyle(detail.channel_more ? theme.text.color : theme.textTertiary.color)
                            .padding(.horizontal, CGFloat(Metrics.keyPadX))
                            .frame(height: CGFloat(Metrics.keyHeight))
                            .background(RoundedRectangle(cornerRadius: CGFloat(Look.Radius.row))
                                .fill(theme.perfCardEdge.color))
                            .contentShape(Rectangle())
                            .onTapGesture { if detail.channel_more { channelOlder() } }
                    }
                }
                .frame(height: CGFloat(Metrics.headingHeight))
                if !visible {
                    bodyText(String(localized: "You cannot see this task's channel", comment: "任务详情·任务频道：不是你能看的频道"),
                             color: theme.textTertiary)
                } else if detail.channel.isEmpty {
                    bodyText(String(localized: "No messages in this channel yet", comment: "任务详情·任务频道：还没有消息"),
                             color: theme.textTertiary)
                } else {
                    ForEach(Array(detail.channel.enumerated()), id: \.offset) { _, line in
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: CGFloat(Metrics.saidHeadGap)) {
                                Text(line.at).font(.system(size: CGFloat(Look.Font.body), design: .monospaced))
                                    .foregroundStyle(theme.textSecondary.color)
                                Text(line.who)
                                    .font(.system(size: CGFloat(Look.Font.body), weight: .semibold, design: .monospaced))
                                    .foregroundStyle(theme.text.color)
                            }
                            bodyText(line.text, color: theme.text)
                                .padding(.bottom, CGFloat(Metrics.saidBottom))
                        }
                    }
                }
            }
            .frame(width: width, alignment: .leading)
        }
    }

    private func saidSection() -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading(detail.said_title)
            ForEach(Array(detail.said.enumerated()), id: \.offset) { _, s in
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: CGFloat(Metrics.saidHeadGap)) {
                        Text(s.at).font(.system(size: CGFloat(Look.Font.body), design: .monospaced)).foregroundStyle(theme.textSecondary.color)
                        Text(s.who).font(.system(size: CGFloat(Look.Font.body), weight: .semibold, design: .monospaced)).foregroundStyle(theme.text.color)
                    }
                    bodyText(s.text, color: theme.text)
                        .padding(.bottom, CGFloat(Metrics.saidBottom))
                }
            }
        }
    }

    private func timeline() -> some View {
        let overrides = Tasks.dispatchOverrides(log: detail.log, dispatches: detail.dispatches)
        return VStack(alignment: .leading, spacing: 0) {
            heading(detail.log_title)
            ForEach(Array(detail.log.enumerated()), id: \.offset) { i, l in
                log(l, overriding: overrides[i], first: i == 0, last: i == detail.log.count - 1)
            }
        }
    }

    @ViewBuilder
    private func topBanner(width: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if let squad = detail.squad {
                squadCard(squad)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let wt = detail.worktree {
                worktreeCard(wt)
                    .frame(width: max(width * 0.22, 190))
            }
            if let tokens = detail.tokens {
                tokenCard(tokens)
                    .frame(width: max(width * 0.24, 210))
            }
        }
    }

    private func squadCard(_ squad: Tasks.SquadDetail) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(String(localized: "Squad seat matrix (\(String(squad.seats.count)) seats · adaptive)", comment: "总控台任务详情：顶栏小队卡片标题，%@ 是席位个数"))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(theme.textSecondary.color)
            HStack(spacing: 6) {
                ForEach(Array(squad.seats.enumerated()), id: \.offset) { _, s in
                    seatTile(s)
                }
            }
        }
        .padding(9)
        .background(theme.dark ? Color.white.opacity(0.04) : Color.black.opacity(0.025))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(theme.dark ? Color.white.opacity(0.12) : Color.black.opacity(0.1), lineWidth: 0.5))
    }

    /// One seat. **Its word is its slot**, read off the core's token: three
    /// readings, three colours -- a seat with somebody in it, one nobody has
    /// taken, one whose terminal has gone. `Seated` is the only one that is
    /// a colour of its own: the other two are the same state told apart by
    /// what it means (see `ControlRoomTasks.SquadSeat.slotWord`).
    private func seatTile(_ s: Tasks.SquadSeat) -> some View {
        let actFg = theme.dark ? Color(red: 0x4A/255.0, green: 0xDE/255.0, blue: 0x80/255.0) : Color(red: 0x04/255.0, green: 0x78/255.0, blue: 0x57/255.0)
        let actBg = theme.dark ? Color(red: 0x4A/255.0, green: 0xDE/255.0, blue: 0x80/255.0).opacity(0.2) : Color(red: 0x10/255.0, green: 0xB9/255.0, blue: 0x81/255.0).opacity(0.15)
        let infoFg = theme.dark ? Color(red: 0x38/255.0, green: 0xBD/255.0, blue: 0xF8/255.0) : Color(red: 0x02/255.0, green: 0x84/255.0, blue: 0xC7/255.0)
        let infoBg = theme.dark ? Color(red: 0x38/255.0, green: 0xBD/255.0, blue: 0xF8/255.0).opacity(0.2) : Color(red: 0x02/255.0, green: 0x84/255.0, blue: 0xC7/255.0).opacity(0.14)
        let idleFg = theme.dark ? Color(red: 0x94/255.0, green: 0xA3/255.0, blue: 0xB8/255.0) : Color(red: 0x4B/255.0, green: 0x55/255.0, blue: 0x63/255.0)
        let idleBg = theme.dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)

        let isSeated = s.slot == "filled"
        let isVacated = s.slot == "vacated"
        let statusFg = isSeated ? actFg : (isVacated ? infoFg : idleFg)
        let statusBg = isSeated ? actBg : (isVacated ? infoBg : idleBg)

        return VStack(alignment: .leading, spacing: 4) {
            // 第 1 行：角色别名 + LEAD 药丸，右侧终端 ID 药丸（严格 16px 等高）
            HStack {
                HStack(spacing: 4) {
                    Text(s.alias)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(theme.text.color)
                    if s.lead {
                        Text(String(localized: "LEAD", comment: "总控台任务详情：小队席位卡上标记带队的那个位子"))
                            .font(.system(size: 8.5, weight: .heavy))
                            .foregroundStyle(theme.dark ? Color.black : Color.white)
                            .padding(.horizontal, 4)
                            .frame(height: 16)
                            .background(theme.dark ? Color(red: 0xF5/255.0, green: 0x9E/255.0, blue: 0x0B/255.0) : Color(red: 0xD9/255.0, green: 0x77/255.0, blue: 0x06/255.0))
                            .cornerRadius(3)
                    }
                }
                Spacer(minLength: 2)
                Text(s.terminal)
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(theme.textTertiary.color)
                    .padding(.horizontal, 4)
                    .frame(height: 16)
                    .background(theme.dark ? Color.white.opacity(0.08) : Color.black.opacity(0.04))
                    .cornerRadius(3)
            }

            // 第 2 行：状态药丸独立第二行，带圆点指示，不溢出卡片
            if let word = s.slotWord {
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusFg)
                        .frame(width: 5, height: 5)
                    Text(word)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(statusFg)
                        .lineLimit(1)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(statusBg)
                .cornerRadius(4)
            }

            // 第 3 行：角色名，自适应缩小字号，完整显示绝不断词换行，绝无省略号
            Text(s.role)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(theme.text.color)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .allowsTightening(true)

            // 第 4 行：CLI / 引擎信息，完整显示
            Text(s.cli)
                .font(.system(size: 9))
                .foregroundStyle(theme.textSecondary.color)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .allowsTightening(true)
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.dark ? Color.white.opacity(0.035) : Color.black.opacity(0.02))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.dark ? Color.white.opacity(0.1) : Color.black.opacity(0.08), lineWidth: 0.5))
    }

    private func worktreeCard(_ wt: Tasks.WorktreeDetail) -> some View {
        let accent = theme.dark ? Color(red: 0x38/255.0, green: 0xBD/255.0, blue: 0xF8/255.0) : Color(red: 0x03/255.0, green: 0x69/255.0, blue: 0xA1/255.0)
        let tagBg = theme.dark ? Color(red: 0x38/255.0, green: 0xBD/255.0, blue: 0xF8/255.0).opacity(0.2) : Color(red: 0x02/255.0, green: 0x84/255.0, blue: 0xC7/255.0).opacity(0.12)
        return VStack(alignment: .leading, spacing: 5) {
            Text(String(localized: "Its own worktree (isolated)", comment: "总控台任务详情：顶栏工作树卡片标题"))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(theme.textSecondary.color)
            HStack(spacing: 4) {
                Text(String(localized: "Branch:", comment: "总控台任务详情：工作树卡片里分支那一行的标签")).font(.system(size: 10)).foregroundStyle(theme.textTertiary.color)
                Text(wt.branch).font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(theme.text.color)
            }
            // A tree that is only planned is not on disk: no path to show,
            // rather than an empty row (the core sends "").
            if !wt.path.isEmpty {
                HStack(alignment: .top, spacing: 4) {
                    Text(String(localized: "Path:", comment: "总控台任务详情：工作树卡片里路径那一行的标签")).font(.system(size: 10)).foregroundStyle(theme.textTertiary.color)
                    Text(wt.path)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(theme.textSecondary.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            HStack(spacing: 4) {
                Text(String(localized: "State:", comment: "总控台任务详情：工作树卡片里状态那一行的标签")).font(.system(size: 10)).foregroundStyle(theme.textTertiary.color)
                if let word = wt.stateWord {
                    Text(word)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(tagBg)
                        .cornerRadius(3)
                }
            }
        }
        .padding(9)
        .background(theme.dark ? Color.white.opacity(0.04) : Color.black.opacity(0.025))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(theme.dark ? Color.white.opacity(0.12) : Color.black.opacity(0.1), lineWidth: 0.5))
    }

    private func tokenCard(_ tokens: Tasks.TokensDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Tokens used (\(tokens.total))", comment: "总控台任务详情：顶栏 Token 卡片标题，%@ 是总计"))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(theme.textSecondary.color)
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(Array(tokens.breakdown.enumerated()), id: \.offset) { _, b in
                        Rectangle()
                            .fill(Color(nsColor: NSColor(hex: b.color) ?? .gray))
                            .frame(width: geo.size.width * CGFloat(b.pct) / 100.0)
                    }
                }
                .cornerRadius(4)
            }
            .frame(height: 8)
            .background(theme.dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
            .cornerRadius(4)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    ForEach(Array(tokens.breakdown.prefix(2).enumerated()), id: \.offset) { _, b in
                        HStack(spacing: 3) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color(nsColor: NSColor(hex: b.color) ?? .gray))
                                .frame(width: 7, height: 7)
                            Text(b.alias).font(.system(size: 9.5)).foregroundStyle(theme.textSecondary.color)
                            Text(b.tokens).font(.system(size: 9.5, weight: .semibold, design: .monospaced)).foregroundStyle(theme.text.color)
                        }
                    }
                }
                if tokens.breakdown.count > 2 {
                    HStack(spacing: 8) {
                        ForEach(Array(tokens.breakdown.dropFirst(2).enumerated()), id: \.offset) { _, b in
                            HStack(spacing: 3) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color(nsColor: NSColor(hex: b.color) ?? .gray))
                                    .frame(width: 7, height: 7)
                                Text(b.alias).font(.system(size: 9.5)).foregroundStyle(theme.textSecondary.color)
                                Text(b.tokens).font(.system(size: 9.5, weight: .semibold, design: .monospaced)).foregroundStyle(theme.text.color)
                            }
                        }
                    }
                }
            }
        }
        .padding(9)
        .background(theme.dark ? Color.white.opacity(0.04) : Color.black.opacity(0.025))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(theme.dark ? Color.white.opacity(0.12) : Color.black.opacity(0.1), lineWidth: 0.5))
    }

    private func heading(_ text: String) -> some View {
        HStack(spacing: CGFloat(Metrics.headingRuleGap)) {
            Text(text).foregroundStyle(theme.textSecondary.color).fixedSize()
            theme.stackTabSeparator.color.frame(height: CGFloat(Look.Line.hairline))
        }
        .frame(height: CGFloat(Metrics.headingHeight))
    }

    /// One line of the history. The track runs through every line from the
    /// first dot to the last; across a gap it is dashed.
    @ViewBuilder
    private func log(_ l: Tasks.LogLine, overriding: String? = nil, first: Bool, last: Bool) -> some View {
        switch l {
        case let .event(at, who, text, isLast, reason, conclusion, sent):
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    Text(at ?? "").font(.system(size: CGFloat(Look.Font.body), design: .monospaced)).foregroundStyle(theme.textSecondary.color)
                        .frame(width: CGFloat(Metrics.logTime), alignment: .leading)
                    track(height: CGFloat(Metrics.logRow), from: first ? CGFloat(Metrics.logRow) / 2 : 0, to: last ? CGFloat(Metrics.logRow) / 2 : CGFloat(Metrics.logRow),
                          dot: isLast ? .filled : .ring, dashed: false)
                    Text(who ?? "").font(.system(size: CGFloat(Look.Font.body), design: .monospaced)).foregroundStyle(theme.textSecondary.color)
                        .frame(width: CGFloat(Metrics.logWho), alignment: .leading)
                    // #3500 (§4.4): a dispatch that did not reach its
                    // terminal is in the problem ink. The line's own words
                    // already say so; this is the same fact where the eye
                    // lands first.
                    Text(overriding ?? text)
                        .foregroundStyle((sent == false ? theme.problemText : theme.text).color)
                        .lineLimit(1).truncationMode(.tail)
                }
                .frame(height: CGFloat(Metrics.logRow))
                // The record's own words under the event that carried
                // them: a progress line's reason and a close's conclusion.
                if let reason {
                    Text("\(String(localized: "Reason", comment: "任务详情·时间线：进度事件的原因")): \(reason)")
                        .foregroundStyle(theme.textSecondary.color)
                        .lineSpacing(Self.bodyLineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, CGFloat(Metrics.logTime + Metrics.logTrack + Metrics.logWho))
                        .padding(.bottom, 2)
                }
                if let conclusion {
                    Text("\(String(localized: "Conclusion", comment: "任务详情·时间线：关单结论")): \(conclusion)")
                        .foregroundStyle(theme.text.color)
                        .lineSpacing(Self.bodyLineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, CGFloat(Metrics.logTime + Metrics.logTrack + Metrics.logWho))
                        .padding(.bottom, 2)
                }
            }
        case let .gap(text):
            HStack(spacing: 0) {
                Color.clear.frame(width: CGFloat(Metrics.logTime))
                track(height: CGFloat(Metrics.logGapRow), from: 0, to: CGFloat(Metrics.logGapRow), dot: nil, dashed: true)
                Text(text).foregroundStyle(theme.textSecondary.color).lineLimit(1)
            }
            .frame(height: CGFloat(Metrics.logGapRow))
        }
    }

    private enum Dot { case ring, filled }

    private func track(height: CGFloat, from: CGFloat, to: CGFloat, dot: Dot?, dashed: Bool) -> some View {
        let x = CGFloat(Metrics.logTrackX)
        return ZStack(alignment: .topLeading) {
            Path { p in p.move(to: CGPoint(x: x, y: from)); p.addLine(to: CGPoint(x: x, y: to)) }
                .stroke(theme.textTertiary.color, style: StrokeStyle(lineWidth: CGFloat(Look.Line.hairline), dash: dashed ? [CGFloat(Metrics.gapDash), CGFloat(Metrics.gapDashGap)] : []))
            if let dot {
                let d = CGFloat(Metrics.logDot)
                Circle()
                    .fill(dot == .filled ? theme.text.color : theme.terminalBackground.color)
                    .overlay(Circle().strokeBorder(dot == .filled ? .clear : theme.textSecondary.color, lineWidth: 1))
                    .frame(width: d, height: d)
                    .offset(x: x - d / 2, y: CGFloat(Metrics.logDotTop))
            }
        }
        .frame(width: CGFloat(Metrics.logTrack), height: height, alignment: .topLeading)
    }
}

private extension View {
    /// Takes the keyboard without the system's ring round the whole page,
    /// as the list does (`controlRoomListFocus`, private to its file).
    @ViewBuilder
    func taskPageFocus() -> some View {
        if #available(macOS 14.0, *) {
            focusable().focusEffectDisabled()
        } else {
            focusable()
        }
    }
}

/// Under a task's line (#2083, plan S2): for the arrow keys' task, the
/// group list's chip and a bar at its left in the main text colour -- the
/// chip alone is all but white on white (1.01 to the page, the design's
/// reading), the bar is what is seen -- lifted while the pointer is on it;
/// with the keyboard elsewhere, an outline and the bar. Under the pointer
/// otherwise, a flat faint ground, the window tabs' hover. **Never a grey
/// ground for the selection.** Its own state, so that the pointer moving
/// over the list redraws one line, not the page.
struct ControlRoomTaskGround: View {
    typealias Look = ControlRoomLook
    typealias Metrics = Look.TaskPage

    var selected: Bool
    /// Whether the page, or its filter box, has the keyboard.
    var keys: Bool
    var width: CGFloat
    var theme: Look.Theme
    @State private var over = false

    var body: some View {
        let height = CGFloat(Metrics.rowHeight)
        let shape = RoundedRectangle(cornerRadius: CGFloat(Look.Radius.row), style: .continuous)
        ZStack(alignment: .topLeading) {
            if selected && keys {
                ControlRoomTaskChip(theme: theme, lifted: over)
            } else if selected {
                shape.strokeBorder(theme.line.color, lineWidth: 1)
            } else {
                shape.fill(over ? theme.windowTabHover.color : Color.clear)
            }
            if selected {
                RoundedRectangle(cornerRadius: CGFloat(Metrics.markRadius))
                    .fill(theme.text.color)
                    .frame(width: CGFloat(Metrics.markWidth), height: height - 2 * CGFloat(Metrics.markInsetY))
                    .offset(x: CGFloat(Metrics.markX), y: CGFloat(Metrics.markInsetY))
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .contentShape(Rectangle())
        .onHover { over = $0 }
    }
}

/// The group list's selection chip (`ControlRoomListView.chip`): a bright
/// piece with a fine band inside its edge, a halo and a short shadow; with
/// the pointer on it, the shadow its lifted values (`selection_*_moving`).
struct ControlRoomTaskChip: View {
    typealias Look = ControlRoomLook

    var theme: Look.Theme
    var lifted: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: CGFloat(Look.Radius.row), style: .continuous)
        let edge = theme.selectionEdge
        let halo = lifted ? (theme.selectionHaloMovingAlpha, theme.selectionHaloMovingBlur, 0.0)
                          : (theme.selectionHaloAlpha, theme.selectionHaloBlur, 0.0)
        let drop = lifted ? (theme.selectionShadowMovingAlpha, theme.selectionShadowMovingBlur, theme.selectionShadowMovingY)
                          : (theme.selectionShadowAlpha, theme.selectionShadowBlur, theme.selectionShadowY)
        shape
            .fill(Color.white.opacity(theme.selectionTint))
            .overlay(
                shape.strokeBorder((edge < 0 ? Color.black : Color.white).opacity(abs(edge)),
                                   lineWidth: CGFloat(Look.Selection.edgeBand))
                    .blur(radius: CGFloat(Look.Selection.edgeBand) / 2)
                    .clipShape(shape)
            )
            .background(shape.shadowOutside([halo, drop]))
    }
}

/// The closed tasks' line (#2083): its words, a rule to the key at its
/// right and what the key does -- "已隐藏 8 条已关闭或已取消的任务 ——— c 或点
/// 这一行显示". A press anywhere on it does what c does. Under the pointer,
/// the flat ground, and no rule.
struct ControlRoomTaskClosedLine: View {
    typealias Look = ControlRoomLook
    typealias Tasks = ControlRoomTasks
    typealias Metrics = Look.TaskPage

    var title: String
    var key: Tasks.Hint?
    var width: CGFloat
    var theme: Look.Theme
    var press: () -> Void
    @State private var over = false

    var body: some View {
        HStack(spacing: CGFloat(Metrics.closedRuleGap)) {
            Text(title).foregroundStyle(theme.textSecondary.color).lineLimit(1)
            (over ? Color.clear : theme.stackTabSeparator.color)
                .frame(height: CGFloat(Look.Line.hairline))
                .frame(maxWidth: .infinity)
            if let key {
                HStack(spacing: CGFloat(Metrics.keyGap)) {
                    Text(key.key)
                        .font(.system(size: CGFloat(Metrics.keyFont), design: .monospaced))
                        .foregroundStyle(theme.text.color)
                        .padding(.horizontal, CGFloat(Metrics.keyPadX))
                        .frame(height: CGFloat(Metrics.keyHeight))
                        .background(RoundedRectangle(cornerRadius: CGFloat(Metrics.keyRadius)).fill(theme.perfCardEdge.color))
                    Text(key.text).foregroundStyle(theme.textSecondary.color)
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, CGFloat(Metrics.rowPadX))
        .frame(width: width, height: CGFloat(Metrics.rowHeight))
        .background(RoundedRectangle(cornerRadius: CGFloat(Look.Radius.row), style: .continuous)
            .fill(over ? theme.windowTabHover.color : Color.clear))
        .contentShape(Rectangle())
        .onHover { over = $0 }
        .onTapGesture(perform: press)
    }
}

/// A vertical scroll view with a fade at an edge while there is more of
/// its content that way (#2083). **Its own state, set only when an edge
/// changes**: the content's place is read on every scroll step, and a page
/// redrawn on every step is what #2082 took away.
struct ControlRoomScrollFades<Content: View>: View {
    var ground: Color
    var fade: CGFloat
    @ViewBuilder var content: Content
    @State private var above = false
    @State private var below = false

    var body: some View {
        GeometryReader { outer in
            ScrollView(.vertical) {
                content.background(GeometryReader { g in
                    Color.clear.preference(key: ControlRoomScrollPlace.self, value: g.frame(in: .named("ControlRoomScrollFades")))
                })
            }
            .coordinateSpace(name: "ControlRoomScrollFades")
            .onPreferenceChange(ControlRoomScrollPlace.self) { at in
                let a = at.minY < -0.5, b = at.maxY > outer.size.height + 0.5
                if a != above { above = a }
                if b != below { below = b }
            }
            .overlay(alignment: .top) {
                if above { edge(from: .top) }
            }
            .overlay(alignment: .bottom) {
                if below { edge(from: .bottom) }
            }
        }
    }

    private func edge(from: UnitPoint) -> some View {
        LinearGradient(colors: [ground, ground.opacity(0)], startPoint: from, endPoint: from == .top ? .bottom : .top)
            .frame(height: fade)
            .allowsHitTesting(false)
    }
}

/// Where `ControlRoomScrollFades`'s content is, in its scroll view.
private struct ControlRoomScrollPlace: PreferenceKey {
    static var defaultValue: CGRect { .zero }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

@MainActor
private struct ControlRoomWebHostChoice: View {
    @ObservedObject var selection: ControlRoomWebHostSelection
    @State private var offer: ControlRoomWebHostSelection.Offer?

    var body: some View {
        Group {
            if selection.serviceStatus != .unavailable {
                HStack {
                    switch selection.serviceStatus {
                    case .unavailable:
                        EmptyView()
                    case .disabled:
                        Button("Turn On Chrome Integration") { selection.enable() }
                    case .awaitingApproval:
                        Button("Open Login Items Settings") { selection.openSystemSettings() }
                        Button("Turn Off Chrome Integration for All Instances") { selection.disable() }
                    case .enabled:
                        Button("Turn Off Chrome Integration for All Instances") { selection.disable() }
                    }
                }
                .disabled(selection.changing)
            }
            if selection.changeFailed {
                Text("Chrome integration could not be changed.")
            }
            if let offer {
                VStack(alignment: .leading) {
                    switch offer.role {
                    case .count:
                        Text("Chrome is asking which Polter instance should receive its error-count sharing request.")
                    case .dom:
                        Text("Chrome is asking which Polter instance should receive its DOM summary request.")
                    case .attach:
                        Text("Chrome is asking which Polter instance should receive its browser debugging request.")
                    }
                    HStack {
                        Button("Use This Polter Instance") {
                            selection.choose(offer, accept: true)
                            refresh()
                        }
                        Button("Decline", role: .cancel) {
                            selection.choose(offer, accept: false)
                            refresh()
                        }
                    }
                }
            }
        }
        .onAppear { refresh() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in refresh() }
    }

    private func refresh() { offer = selection.pending() }
}

@MainActor
private struct ControlRoomBrowserConsentControls: View {
    let debugger: ControlRoomWebDebugger
    let executionControl: Bool
    @State private var pending: ControlRoomWebDebugger.Pending?
    @State private var selected: ControlRoomWebDebugger.Pending.Candidate?
    @State private var active = false

    var body: some View {
        Group {
            if let pending {
                VStack(alignment: .leading) {
                    switch pending.scope {
                    case .observe:
                        Text("Allow the selected task session to inspect the current page and read browser diagnostics.")
                    case .control:
                        Text("Allow the selected task session to inspect the current page, manage breakpoints, and pause, step through, or resume its execution.")
                    case .interact:
                        Text("Allow the selected task session to request clicks and text entry on this page. Confirm each action on the selected control in Chrome.")
                    case nil:
                        Text("Allow the selected task session to count elements, links, and forms on the current page.")
                    }
                    HStack {
                        Menu(executionControl ? "Choose Task Session for Debugging" : "Choose Task Session for DOM Summary") {
                            ForEach(pending.candidates) { candidate in
                                Button(candidate.label) { selected = candidate }
                            }
                        }
                        Button(executionControl ? "Decline Debugging" : "Decline DOM Access", role: .cancel) {
                            debugger.revoke(pending.request_id)
                            refresh()
                        }
                    }
                    if let selected {
                        Text(selected.label)
                        Button(approvalLabel(pending.scope)) {
                            debugger.confirm(pending.request_id, candidate: selected.id)
                            refresh()
                        }
                    }
                }
            } else if active, let request = debugger.approved {
                HStack {
                    Text(executionControl ? "Browser debugging authorized" : "DOM summary authorized")
                    Button(executionControl ? "Stop Browser Debugging" : "Stop DOM Access") {
                        debugger.revoke(request)
                        refresh()
                    }
                }
            }
        }
        .onAppear { refresh() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in refresh() }
    }

    private func approvalLabel(_ scope: ControlRoomWebDebugger.Pending.Scope?) -> LocalizedStringKey {
        switch scope {
        case .observe: "Allow Read-Only Diagnostics"
        case .control: "Allow Debugging and Execution Control"
        case .interact: "Allow Interaction Requests"
        case nil: "Allow DOM Summary"
        }
    }

    private func refresh() {
        active = debugger.status() == 3
        let offered = active ? nil : debugger.pending()
        if offered != pending { selected = nil }
        pending = offered
    }
}
