import Foundation
import Testing
@testable import Ghostty

/// The Windows host's `tasks` and `tasks_scene` expectations, from the same
/// fake answers.
struct TasksTests {
    typealias T = ControlRoomTasks
    static let dir = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("windows/control-room/testdata")
    func open() throws -> Data { try Data(contentsOf: Self.dir.appendingPathComponent("tasks-open.json")) }
    func closed() throws -> Data { try Data(contentsOf: Self.dir.appendingPathComponent("tasks-closed.json")) }
    func fixture(_ name: String) throws -> Data { try Data(contentsOf: Self.dir.appendingPathComponent("\(name).json")) }
    func replaced(_ d: Data, _ a: String, _ b: String) -> Data {
        var s = String(data: d, encoding: .utf8)!
        s.replaceSubrange(s.range(of: a)!, with: b)
        return Data(s.utf8)
    }

    @Test func testTheFakeAnswersAreReadWhole() throws {
        let t = try T.decode(open())
        #expect(same(t.open.count, 6))
        #expect(t.closed.isEmpty)
        #expect(same(t.closed_count, 8))
        let opened = t.open.filter { $0.detail != nil }
        #expect(same(opened.count, 1))
        #expect(opened[0].bold)
        let d = opened[0].detail!
        #expect(same(d.log.filter { if case .gap = $0 { return true } else { return false } }.count, 2))
        if case let .event(_, _, _, last, _, _, _)? = d.log.last { #expect(last) } else { Issue.record("the last line is an event") }
        #expect(same(d.said.count, 4))
        // c is no longer among them: it is at the strip's right (#2083).
        #expect(same(t.hints.count, 3))
        let c = try T.decode(closed())
        #expect(same(c.closed.count, 8))
        #expect(c.closed.allSatisfy { $0.glyph == .closed && !$0.bold })
        #expect(same(c.inOrder.count, 14))
    }

    /// A glyph or a kind of line this build does not know: that symbol, or
    /// that line, is left out and said -- no longer the page (group seq 309).
    @Test func aGlyphOrALineThisBuildDoesNotKnowCostsOnlyItsItem() throws {
        let g = try T.decode(replaced(open(), "\"glyph\": \"working\"", "\"glyph\": \"sleeping\""))
        #expect(g.open.filter { $0.glyph == nil }.count == 1)
        #expect(g.missing.contains { $0.hasSuffix(".glyph") })
        let e = try T.decode(replaced(open(), "\"entry\": \"gap\"", "\"entry\": \"pause\""))
        #expect(e.missing.contains { $0.hasSuffix(".entry") })
        #expect(throws: T.DecodeError.refused("NoSuchTask")) { try T.decode(Data("{\"error\":\"NoSuchTask\"}".utf8)) }
    }

    @Test func testTheRequestSaysTheOpenTaskOnlyWhenThereIsOne() {
        #expect(T.request(group: "web-app", openTask: 215, closed: false) == "{\"page\":\"tasks\",\"group\":\"web-app\",\"open_task\":215,\"closed\":false}")
        #expect(T.request(group: "a\"b", openTask: nil, closed: true) == "{\"page\":\"tasks\",\"group\":\"a\\\"b\",\"closed\":true}")
        // #2083: the filter box's words, "" while it is empty, none without it.
        // The selected one, for what Enter says it will do.
        #expect(T.request(group: "g", openTask: 215, closed: false, selected: 218) == "{\"page\":\"tasks\",\"group\":\"g\",\"open_task\":215,\"selected\":218,\"closed\":false}")
        #expect(T.request(group: "g", openTask: nil, closed: false, filter: "") == "{\"page\":\"tasks\",\"group\":\"g\",\"closed\":false,\"filter\":\"\"}")
        #expect(T.request(group: "g", openTask: nil, closed: false, filter: "批\"量") == "{\"page\":\"tasks\",\"group\":\"g\",\"closed\":false,\"filter\":\"批\\\"量\"}")
    }

    /// #2083: the closed tasks' line and its key, the strip's right-hand
    /// key -- the core's words, read as they are.
    @Test func theClosedLineAndItsKeysAreTheCores() throws {
        let t = try T.decode(open())
        #expect(t.closed_title == "已隐藏 8 条已关闭或已取消的任务")
        #expect(t.closed_key == T.Hint(key: "c", text: "或点这一行显示"))
        #expect(t.hint_closed == T.Hint(key: "c", text: "显示已关闭的 8 条"))
        #expect(t.filter == nil && t.no_match == nil)
        #expect(t.open.allSatisfy { $0.title_parts == nil })
        let c = try T.decode(closed())
        #expect(c.closed_title == "已关闭或已取消的 8 条")
        #expect(c.hint_closed?.text == "隐藏已关闭的")
        // None closed: no line, and nothing said of it at the right.
        let n = try T.decode(fixture("tasks-nulls"))
        #expect(n.closed_title == nil && n.closed_key == nil && n.hint_closed == nil)
    }

    /// #2083: the core's own answers (0x1c0de's examples, made by
    /// TaskPage.zig) read whole: nothing missing.
    @Test func theCoresOwnAnswersAreReadWhole() throws {
        for name in ["core-tasks-filtered", "core-tasks-no_match", "core-tasks-expanded", "core-tasks-closed_shown"] {
            let t = try T.decode(fixture(name))
            #expect(t.missing == [], "\(name)")
            #expect(same(t.hints.count, 3))
        }
        let f = try T.decode(fixture("core-tasks-filtered"))
        let parts = try #require(f.open.first?.title_parts)
        #expect(parts.map(\.text).joined() == f.open[0].title)
        #expect(parts.contains { $0.hit })
        let n = try T.decode(fixture("core-tasks-no_match"))
        #expect(n.open.isEmpty && n.no_match != nil && n.closed_title == nil)
    }

    /// #2083: **the core filters** and cuts each title where it found the
    /// words; the page draws the pieces and says what the core says.
    @Test func aFilteredAnswerIsReadPieceByPiece() throws {
        let t = try T.decode(fixture("tasks-filter"))
        #expect(t.filter == T.Filter(prompt: "按标题筛选", text: "批量", count: "2 / 6 条", clear: T.Hint(key: "Esc", text: "清空")))
        #expect(same(t.open.map(\.id), [216, 218]))
        for task in t.open {
            let parts = try #require(task.title_parts)
            #expect(parts.map(\.text).joined() == task.title)
            #expect(parts.filter(\.hit).map(\.text) == ["批量"])
        }
        // None closed holds it: no closed line.
        #expect(t.closed_title == nil)
        #expect(t.missing == [])
        let m = try T.decode(fixture("tasks-nomatch"))
        #expect(m.open.isEmpty)
        #expect(m.no_match == T.NoMatch(title: "没有标题里含「弹窗」的任务", detail: "已关闭的也找过了。按 Esc 清空筛选。"))
        #expect(m.missing == [])
    }

    @Test func testTheArrowsGoThroughInOrderAndStopAtTheEnds() throws {
        let t = try T.decode(closed())
        #expect(same(T.step(t, from: nil, down: true), 214))
        #expect(same(T.step(t, from: 214, down: false), 214))
        #expect(same(T.step(t, from: 219, down: true), 213))
        #expect(same(T.step(t, from: 206, down: true), 206))
        #expect(same(T.step(t, from: 999, down: true), 214))
    }

    @Test func testTheColumnsStandAsV9HasThem() {
        // A line 1000 wide from x 24 on Windows; here from 0.
        let c = T.columns(width: 1000)
        #expect(same(c[0].x, 12)); #expect(same(c[0].width, 26))
        #expect(same(c[1].x, 38)); #expect(same(c[1].width, 60))
        #expect(same(c[2].x, 98)); #expect(same(c[2].width, 104))
        #expect(same(c[3].x, 202))
        #expect(same(c[5].x + c[5].width, 988)); #expect(same(c[5].width, 96))
        #expect(c[4].x + c[4].width == c[5].x); #expect(same(c[4].width, 120))
        #expect(c[3].x + c[3].width == c[4].x)
    }

    /// #2083: narrower than `title_min` for the title, the idle column goes
    /// and the owner's narrows: at 630 the title still has its 200.
    @Test func narrowTheIdleColumnGoes() {
        let wide = T.columns(width: 630)
        #expect(same(wide[3].width, 200)); #expect(same(wide[5].width, 96)); #expect(same(wide[4].width, 120))
        let narrow = T.columns(width: 629)
        #expect(same(narrow[5].width, 0)); #expect(same(narrow[4].width, 96))
        #expect(same(narrow[4].x + narrow[4].width, 617))
        #expect(same(narrow[3].width, 617 - 96 - 202))
    }

    @Test func testEachStateWearsItsOwnSymbolAndColourKey() {
        let t = ControlRoomLook.theme(dark: true)
        #expect(T.Glyph.allCases.map(T.symbol) == ["circle", "clock", "minus.circle", "checkmark.circle", "checkmark", "xmark.circle"])
        #expect(T.color(.working, theme: t) == t.taskWorking)
        #expect(T.color(.closed, theme: t) == t.taskClosed)
        #expect(T.color(.cancelled, theme: t) == t.taskCancelled)
    }

    /// The Windows host's nominal widths (`perf_scene` tests' `nominal`): a
    /// cell a character, two a wide one, `StackTab.nominalCellWidth` each.
    static func nominal(_ s: String) -> CGFloat {
        CGFloat(s.unicodeScalars.reduce(0) { $0 + ($1.value >= 0x2E80 ? 2 : 1) }) * CGFloat(ControlRoomLook.StackTab.nominalCellWidth)
    }

    /// The goal a line at a time (#2060), as the chat's brief is: each line
    /// wrapped on its own, the empty ones skipped, two rows at most. The
    /// rows the Windows host's `tasks_scene::goal_rows` gives for the same
    /// lines and widths.
    @Test func theGoalIsItsLinesEachWrappedAndTwoRowsAtMost() {
        let lines = ["第 5 轮进行中（2026-10-22）：", "", "- frontend：列表多选和工具条", "- api: PATCH /api/tasks"]
        #expect(T.goalRows(lines, width: 1000, measure: Self.nominal) == [lines[0], lines[2]])
        // The first line wrapping to two leaves no room for the second --
        // and breaks where the Windows host breaks it: before the bracket,
        // not at the one space (task 2105; it was 「第 5」).
        #expect(T.goalRows(lines, width: 160, measure: Self.nominal) == ["第 5 轮进行中", "（2026-10-22）："])
        #expect(T.goalRows([], width: 1000, measure: Self.nominal) == [])
        #expect(T.goalRows([lines[3]], width: 1000, measure: Self.nominal) == [lines[3]])
        // A closing mark never begins a row: the character before goes
        // down with it (推出), as `tasks_scene::break_before`.
        #expect(T.wrap("一二三四五。六七", width: 5 * 16, measure: Self.nominal) == ["一二三四", "五。六七"])
    }

    /// Task 2105, the same three as the Windows host's `layout::wrap_tests`:
    /// Chinese breaks where the row is full, a word stays whole at its edge
    /// with Chinese, and words still break at their last space.
    @Test func chineseBreaksWhereTheRowIsFullAndAWordStaysWhole() {
        let cell = CGFloat(ControlRoomLook.StackTab.nominalCellWidth)
        #expect(T.wrap("第 6 轮进行中，收尾文案和用例", width: 16 * cell, measure: Self.nominal) == ["第 6 轮进行中，", "收尾文案和用例"])
        #expect(T.wrap("中文中文hello world", width: 12 * cell, measure: Self.nominal) == ["中文中文", "hello world"])
        #expect(T.wrap("the quick brown fox", width: 10 * cell, measure: Self.nominal) == ["the quick", "brown fox"])
    }

    @Test func theGoalLinesAreRead() throws {
        let t = try T.decode(open())
        #expect(t.goal_lines == [t.goal])
        #expect(t.missing == [])
    }

    /// #3500: record v2's keys, read whole -- the task's own channel and
    /// the public mentions are two lists, and the timeline carries its
    /// reason and whether a dispatch reached.
    @Test func recordV2IsReadWithTheChannelAndTheMentionsApart() throws {
        let t = try T.decode(fixture("tasks-v2"))
        #expect(t.missing == [])
        let d = try #require(t.open.first { $0.id == 3500 }?.detail)
        #expect(d.record_v2 && !d.isLegacy)
        #expect(d.body_source == "task" && d.body.contains("真实任务原文"))
        #expect(d.acceptance == "双端都能打开详情；旧任务不出现伪造的原文；频道能往前翻页。")
        #expect(d.creator == "总管")
        #expect(d.related.map(\.id) == [3499, 3480])
        #expect(d.related.map(\.state) == ["open", "closed"])
        #expect(d.dispatches.count == 4)
        #expect(d.dispatches[0].sent && d.dispatches[0].why.isEmpty)
        #expect(!d.dispatches[1].sent && d.dispatches[1].why == "NoAgent")
        #expect(d.channel.map(\.seq) == [4101, 4102])
        #expect(d.channel_visible == true && d.channel_more)
        #expect(d.said.count == 1 && d.said[0].text.contains("#3500"))
        #expect(!d.channel.contains { $0.text == d.said[0].text })
        let events = d.log.compactMap { line -> (String?, Bool?)? in
            if case let .event(_, _, _, _, reason, _, sent) = line { return (reason, sent) }
            return nil
        }
        #expect(events.contains { $0.0 == "等 3499 冻结契约" })
        #expect(events.filter { $0.1 == false }.count == 1)
        // The single-person dispatch's timeline line names its recipient
        // (the owner), not the core's hole "已发送给 ".
        let overrides = T.dispatchOverrides(log: d.log, dispatches: d.dispatches)
        #expect(overrides.contains { $0 == "Sent to 0xabc1" })
        #expect(overrides.contains { $0 == "Sent to an unknown recipient" })
        #expect(!overrides.contains { $0 == "已发送给 " })
        // A change of hands does not change an old dispatch's recipient:
        // the record's target is what is drawn, not the task's owner.
        let other = replaced(try fixture("tasks-v2"), "\"owner\": \"界面开发\"", "\"owner\": \"换过人\"")
        let od = try #require(try T.decode(other).open.first { $0.id == 3500 }?.detail)
        let otherOverrides = T.dispatchOverrides(log: od.log, dispatches: od.dispatches)
        #expect(otherOverrides.contains { $0 == "Sent to 0xabc1" })
        #expect(!otherOverrides.contains { $0?.contains("换过人") == true })
    }

    /// #3500: a dispatch's recipient comes from the record -- the terminal
    /// it went to, else the seat -- and never from the task's current
    /// owner. A record with neither says "unknown"; a named seat keeps the
    /// core's own words.
    @Test func aDispatchRecipientComesFromTheRecordNotFromTheCurrentOwner() {
        #expect(T.dispatchRecipient(seat: "", target: "0xabc1") == "0xabc1")
        #expect(T.dispatchRecipient(seat: "测试", target: "0xabc1") == "0xabc1")
        #expect(T.dispatchRecipient(seat: "测试", target: "") == "测试")
        #expect(T.dispatchRecipient(seat: "", target: "") == nil)
        #expect(T.singleDispatchText(sent: true, seat: "", target: "0xabc1")?.contains("0xabc1") == true)
        #expect(T.singleDispatchText(sent: false, seat: "", target: "0xabc1")?.contains("0xabc1") == true)
        #expect(T.singleDispatchText(sent: true, seat: "", target: "") != nil)
        #expect(T.singleDispatchText(sent: true, seat: "", target: "") != T.singleDispatchText(sent: false, seat: "", target: ""))
        #expect(T.singleDispatchText(sent: true, seat: "测试", target: "0xabc1") == nil)
    }

    /// #3500: **the page's section order is the one tested here.** Narrow,
    /// the channel and the public mentions come after the timeline, not in
    /// a right column that would be too narrow to draw; wide, they are the
    /// right column; a pre-v2 answer has the mentions too, under the
    /// history when narrow.
    @Test func noWidthDropsTheTaskChannelOrThePublicMentions() {
        let narrow = T.narrowPlaces(hasRelated: true, hasChannel: true)
        #expect(narrow == [.original, .acceptance, .related, .dispatch, .timeline, .channel, .mentions])
        #expect(T.narrowPlaces(hasRelated: false, hasChannel: false) == [.original, .acceptance, .dispatch, .timeline, .mentions])
        let left = T.wideLeftPlaces(hasRelated: true)
        let right = T.wideRightPlaces(hasChannel: true)
        #expect(left == [.original, .acceptance, .related, .dispatch, .timeline])
        #expect(right == [.channel, .mentions])
        #expect(T.wideRightPlaces(hasChannel: false) == [.mentions])
        let oldNarrow = T.oldPlaces(narrow: true)
        #expect(oldNarrow.left == [.original, .timeline, .mentions] && oldNarrow.right.isEmpty)
        let oldWide = T.oldPlaces(narrow: false)
        #expect(oldWide.left == [.original, .timeline] && oldWide.right == [.mentions])
        #expect(T.narrowDetail(width: 759) && !T.narrowDetail(width: 760))
    }

    /// #3500: a channel that is not yours is a third reading, not empty.
    @Test func aChannelThatIsNotYoursIsNeitherEmptyNorAbsent() throws {
        let hidden = replaced(try fixture("tasks-v2"), "\"channel_visible\": true", "\"channel_visible\": false")
        let d = try #require(try T.decode(hidden).open.first { $0.id == 3500 }?.detail)
        #expect(d.channel_visible == false)
    }

    /// #3500: a v2 core's old task says what is not recorded, and its real
    /// channel is still there.
    @Test func aV2LegacyTaskKeepsWhatItsRecordsHave() throws {
        let t = try T.decode(fixture("tasks-v2-legacy"))
        #expect(t.missing == [])
        let d = try #require(t.closed.first?.detail)
        #expect(d.record_v2 && d.isLegacy)
        #expect(d.acceptance.isEmpty && d.creator.isEmpty && d.dispatches.isEmpty && d.related.isEmpty)
        #expect(d.channel.count == 2 && d.channel_visible == true && !d.channel_more)
    }

    /// #3500: an answer from a core before record v2 has none of the keys:
    /// that is compatibility, not absence.
    @Test func aCoreBeforeRecordV2IsStillTheOldPage() throws {
        let d = try #require(try T.decode(open()).open.compactMap(\.detail).first)
        #expect(!d.record_v2)
        #expect(d.channel_visible == nil)
        #expect(d.acceptance.isEmpty && d.dispatches.isEmpty && d.channel.isEmpty)
    }

    /// #3500: the channel's cursor and size go in the request only while
    /// paging; the chips are laid in rows that fit.
    @Test func theChannelCursorAndTheChipsAreThePagesOwn() {
        #expect(T.request(group: "g", openTask: 3500, closed: false, selected: 3500, channelBefore: 4098, channelLimit: 30)
                == "{\"page\":\"tasks\",\"group\":\"g\",\"open_task\":3500,\"selected\":3500,\"closed\":false,\"channel_before\":4098,\"channel_limit\":30}")
        #expect(T.request(group: "g", openTask: 3500, closed: false) == "{\"page\":\"tasks\",\"group\":\"g\",\"open_task\":3500,\"closed\":false}")
        let rel = [T.Related(id: 1, title: "a", state: "open"),
                   T.Related(id: 2, title: "b", state: "open"),
                   T.Related(id: 3, title: "c", state: "closed")]
        let each: (String) -> CGFloat = { CGFloat($0.count) * 10 }
        let rows = T.relatedRows(rel, width: 120, measure: each)
        #expect(rows.map { $0.map(\.id) } == [[1, 2], [3]])
        #expect(T.relatedRows(rel, width: 1000, measure: each).map { $0.map(\.id) } == [[1, 2, 3]])
        #expect(T.sentWord(true) != T.sentWord(false))
        #expect(T.whyWord("NoAgent") != "NoAgent")
        #expect(T.whyWord("SomeNewCode") == "SomeNewCode")
    }

    // ------------------------------------------------ channel pages
    // #3500: the same cases as the Windows host's `ChannelPages` tests --
    // a page boundary, an older page in front, new messages at the end, a
    // stale page after a task switch, and a channel not yours to see.

    static func line(_ seq: UInt64) -> T.ChannelLine {
        T.ChannelLine(seq: seq, at: "", who: "", text: "m\(seq)")
    }
    static func page(_ seqs: [UInt64], more: Bool) -> [T.ChannelLine] {
        seqs.map(line)
    }
    static func seqs(_ p: T.ChannelPages) -> [UInt64] { p.entries.map(\.seq) }

    @Test func aChannelPageBoundaryIsKeptOnceAndAnOlderPageGoesInFront() {
        var p = T.ChannelPages()
        p.reset(to: 7)
        p.merge(task: 7, visible: true, page: Self.page([5, 6, 7], more: true), pageMore: true, older: false)
        #expect(Self.seqs(p) == [5, 6, 7] && p.more)
        // 5 is on both pages: it is kept once, and the older page is first.
        p.merge(task: 7, visible: true, page: Self.page([3, 4, 5], more: true), pageMore: true, older: true)
        #expect(Self.seqs(p) == [3, 4, 5, 6, 7] && p.more)
        // The oldest page: no more, and a later newest page does not undo it.
        p.merge(task: 7, visible: true, page: Self.page([1, 2, 3], more: false), pageMore: false, older: true)
        #expect(Self.seqs(p) == [1, 2, 3, 4, 5, 6, 7] && !p.more)
        p.merge(task: 7, visible: true, page: Self.page([6, 7, 8], more: true), pageMore: true, older: false)
        #expect(Self.seqs(p) == [1, 2, 3, 4, 5, 6, 7, 8] && !p.more)
    }

    @Test func newMessagesAreAddedAtTheEndOfTheChannel() {
        var p = T.ChannelPages()
        p.reset(to: 7)
        p.merge(task: 7, visible: true, page: Self.page([1, 2, 3], more: false), pageMore: false, older: false)
        p.merge(task: 7, visible: true, page: Self.page([2, 3, 4], more: true), pageMore: true, older: false)
        #expect(Self.seqs(p) == [1, 2, 3, 4] && p.more)
    }

    @Test func aPageForATaskNoLongerOpenIsDropped() {
        var p = T.ChannelPages()
        p.reset(to: 7)
        p.merge(task: 7, visible: true, page: Self.page([1, 2, 3], more: false), pageMore: false, older: false)
        p.reset(to: 8)
        #expect(p.entries.isEmpty && !p.more)
        p.merge(task: 7, visible: true, page: Self.page([4, 5], more: true), pageMore: true, older: true)
        #expect(p.entries.isEmpty)
        p.merge(task: 8, visible: true, page: Self.page([9, 10], more: false), pageMore: false, older: false)
        #expect(Self.seqs(p) == [9, 10])
    }

    @Test func aChannelThatIsNotYoursIsEmptyWithNoOlderControl() {
        var p = T.ChannelPages()
        p.reset(to: 7)
        p.merge(task: 7, visible: true, page: Self.page([1, 2], more: true), pageMore: true, older: false)
        p.merge(task: 7, visible: false, page: [], pageMore: false, older: false)
        #expect(p.entries.isEmpty && !p.more)
        // Access coming back starts afresh; it is not "the history ended".
        p.merge(task: 7, visible: true, page: Self.page([0], more: true), pageMore: true, older: true)
        #expect(Self.seqs(p) == [0] && p.more)
    }

    @Test func aPageFromACoreBeforeTheKeyChangesNothing() {
        var p = T.ChannelPages()
        p.reset(to: 7)
        p.merge(task: 7, visible: true, page: Self.page([1], more: false), pageMore: false, older: false)
        p.merge(task: 7, visible: nil, page: Self.page([2], more: true), pageMore: true, older: false)
        #expect(Self.seqs(p) == [1] && !p.more)
    }
}

/// Both sides one type, so that a literal takes the other side's -- what
/// XCTAssertEqual's one generic parameter did.
private func same<T: Equatable>(_ a: T, _ b: T) -> Bool { a == b }
