import AppKit
import GhosttyKit

/// macOS's port of the project file defined in `src/Project.zig` -- the same
/// relationship `macos/Sources/Features/Splits/SplitTree.swift` has to the
/// core's split-tree shape, and `windows/projectfile` has on the Windows
/// side. **Read `Project.zig`'s module comment before changing anything
/// here**: the format, its versions, what a read puts right, and the
/// rules for writing a string and a number are written down there, once.
/// This file only restates the parts that shape the Swift types.
///
/// What holds the three implementations together is `test/project-format/`:
/// the files there are made by `src/Project.zig`'s tests, and
/// `SharedProjectFilesTests` reads every one and has to write the same bytes
/// back. Nothing here makes those files.
///
/// Deliberately **not** built on `SplitTree<Ghostty.SurfaceView>`'s own
/// `Codable` conformance (the one `TerminalRestorableState` uses for window
/// restoration): that conformance's leaf shape (`pwd`/`uuid`/`title`/
/// `isUserSetTitle`) is a macOS-only restoration format, not this
/// cross-platform one, and its `init(from:)` spins up a live terminal
/// process per leaf as a side effect of decoding -- exactly wrong for
/// something a picker lists without opening. `ProjectFile`/`ProjectNode`
/// are the inert, side-effect-free data; `capture`/`materialize` below are
/// the two, explicit, one-directional bridges to and from live surfaces.
///
/// What the app does with a file once it is read -- which tab is which
/// page, what a save makes of the tabs that are open and the pages that are
/// not -- is `ProjectPages`, and the part that holds real tabs is
/// `ProjectSession`.
///
/// **No memberwise default anywhere in this file's types**, and `encoded()`
/// is the only way to bytes: `ProjectFile` is not `Encodable`, so nothing
/// can hand it to a `JSONEncoder`, whose bytes are not the format's.
struct ProjectFile: Equatable {
    /// The format this build writes, and the latest it reads.
    static let formatVersion = 4

    let name: String

    /// Unix seconds, a whole number: `Project.zig`'s reader requires a JSON
    /// *integer*, so this is never a `Date` or a `Double`.
    let savedAt: Int

    /// The group this project is the project of, or nil for a project with
    /// no group. A project has at most one.
    let group: String?

    /// The project's colour, which its pages' project mark is drawn in
    /// (task 1796); `.none` when it has been given none yet. A pane colour
    /// but `.purple`, the supervisor's flag (`ProjectTone`). Every writer
    /// carries it from what it read: one that dropped it would lose what
    /// the user chose.
    let color: PaneColor

    /// The windows, in an order that stays the same from one save to the
    /// next (`ProjectPages.updated`) -- not the order they are stacked in on
    /// screen. Empty for a project
    /// with nothing in it.
    let windows: [ProjectWindow]

    /// The next scrollback snapshot number this project will hand out --
    /// see `ProjectScrollback.Allocator`. **One counter for the whole
    /// project**, whatever window or tab a pane is in: every snapshot of a
    /// project is in one directory. Only ever grows, so a number that
    /// belonged to a pane that has since closed is never given to a new one
    /// (which would restore the old pane's history into the new pane).
    /// Absent in files written before snapshots existed.
    let nextScrollback: Int?

    /// The snapshot names of the panes the project's supervisor opened
    /// (task 3491, `opened_by_supervisor` in `src/Project.zig`): workers
    /// and plain terminals alike, by the one name a pane keeps for life.
    /// It is how the control room closes those panes with the supervisor
    /// after a restart. Empty in a file before format 4, which is "the file
    /// does not say", never read as "the supervisor opened nothing".
    let openedBySupervisor: [String]

    init(
        name: String, savedAt: Int, group: String?, color: PaneColor, windows: [ProjectWindow],
        nextScrollback: Int?, openedBySupervisor: [String] = []
    ) {
        self.name = name
        self.savedAt = savedAt
        self.group = group
        self.color = color
        self.windows = windows
        self.nextScrollback = nextScrollback
        self.openedBySupervisor = openedBySupervisor
    }

    /// A project of one window with one tab and no group, the window's
    /// frame not recorded -- what every project was before format 2. A nil
    /// `root` is a project with nothing in it.
    static func oneTab(name: String, savedAt: Int, root: ProjectNode?, nextScrollback: Int?) -> ProjectFile {
        ProjectFile(
            name: name,
            savedAt: savedAt,
            group: nil,
            color: .none,
            windows: root.map { [ProjectWindow(frame: nil, front: 0, tabs: [ProjectTab(root: $0, title: "")])] } ?? [],
            nextScrollback: nextScrollback)
    }

    /// The tree of the first window's first tab, or nil for a project with
    /// nothing in it. **Nothing that saves or opens a project uses this**:
    /// it is for the settings window's thumbnail, which still draws one
    /// page, and for tests that build a project of one page.
    var firstTab: ProjectNode? {
        windows.first?.tabs.first?.root
    }

    /// Every tab's tree: windows in order, and each window's tabs in order.
    var tabs: [ProjectNode] {
        windows.flatMap { $0.tabs.map(\.root) }
    }

    /// The same project under another name and time: its windows, its
    /// group, its colour and its counter go with it.
    func with(name: String, savedAt: Int) -> ProjectFile {
        ProjectFile(
            name: name, savedAt: savedAt, group: group, color: color, windows: windows,
            nextScrollback: nextScrollback, openedBySupervisor: openedBySupervisor)
    }

    /// The same project in another colour, and nothing else changed.
    func with(color: PaneColor) -> ProjectFile {
        ProjectFile(
            name: name, savedAt: savedAt, group: group, color: color, windows: windows,
            nextScrollback: nextScrollback, openedBySupervisor: openedBySupervisor)
    }

    /// Every snapshot filename the project refers to, in any window or tab
    /// -- what a save must count as taken and must not prune.
    var scrollbackFilenames: [String] {
        tabs.flatMap(\.scrollbackFilenames)
    }

    /// Convenience for UI code that wants a `Date` to format.
    var savedAtDate: Date {
        Date(timeIntervalSince1970: TimeInterval(savedAt))
    }

    /// How many panes the first window's first tab has, without
    /// materializing any of them -- the page the settings window draws.
    var paneCount: Int {
        firstTab?.leafCount ?? 0
    }
}

/// One window: its tabs in the order they stood, and which was in front.
struct ProjectWindow: Equatable {
    /// Nil when nothing recorded it, which is every window out of a format
    /// 1 file.
    let frame: ProjectFrame?
    /// The index, in `tabs`, of the tab that was showing.
    let front: Int
    /// Never empty in anything `ProjectFile.decode` returns.
    let tabs: [ProjectTab]
}

/// One tab: a tree of panes, and the name somebody gave the tab.
struct ProjectTab: Equatable {
    let root: ProjectNode
    /// The tab's chosen name -- renamed by hand, "Change Tab Title…", or
    /// `set_tab_title` (`BaseTerminalController.titleOverride`) -- or empty
    /// for none (format 3, task 1722). **Not** what the program in the
    /// terminal calls itself: that is the program's to say again.
    let title: String

    /// What the tab's `titleOverride` is when the page opens: nil for none.
    var titleOverride: String? { title.isEmpty ? nil : title }
}

/// Where a window was and how big, **as its host had it and nothing more**:
/// in that host's own units, from the corner `origin` names. The screen it
/// was on may be gone when the project is opened again; bringing the window
/// back onto one that is there belongs to whoever opens it.
struct ProjectFrame: Equatable {
    /// Which corner of the screen the frame is measured from. AppKit
    /// measures up from the bottom left and Win32 down from the top left,
    /// and the same four numbers are two different places.
    enum Origin: String {
        case topLeft = "top_left"
        case bottomLeft = "bottom_left"
    }

    let origin: Origin
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

/// Who was working in a pane when the project was saved.
///
/// **Nobody and not known are two answers, and neither is a default.** A
/// pane a person ran a shell in is `.none`; a pane out of a format 1 file,
/// or one nothing could tell about, is `.unknown`.
enum ProjectAgent: Equatable {
    /// Nothing recorded who, if anybody, was here.
    case unknown
    /// Nobody: a pane with no agent in it.
    case none
    /// `role`, `cli` and `session` are the words a group's own file keeps
    /// for its last supervisor under the same names (`LastSupervisor` in
    /// `src/poltergeist/Chat.zig`): each is empty when the agent had none or
    /// nobody could tell which. At most one pane of a project has
    /// `supervisor` set; `ProjectFile.decode` never hands back two.
    case agent(role: String, cli: String, session: String, supervisor: Bool)

    var isSupervisor: Bool {
        if case .agent(_, _, _, true) = self { return true }
        return false
    }
}

/// One node of a project's layout tree. Mirrors `Project.Node` in
/// `src/Project.zig` field for field.
indirect enum ProjectNode: Equatable {
    /// `scrollback` is a snapshot filename inside the project's
    /// `ProjectScrollback.directory`, or empty for a pane saved without one.
    /// Only ever a name `ProjectScrollback.filename(number:)` produces --
    /// the reader drops anything else.
    ///
    /// `bySupervisor` is whether the project's supervisor opened the pane.
    /// It is the pane's and not the agent's: the agent leaves, the pane is
    /// nobody's, and it is still one the supervisor may use again. False
    /// is also what a pane nothing recorded this for reads as.
    ///
    /// The four after it are new with format 3 (task 1699), each written
    /// only when it is not the default and each a damaged file when written
    /// any other way (`Project.zig`'s module comment says why):
    ///
    /// - `supervisorSeat`: the pane is where the project's supervisor sits.
    ///   The pane's, not the agent's, for the reason `bySupervisor` is; at
    ///   most one pane of a project has it (`puttingRight`). A format 2 file's
    ///   seat is the pane whose agent is the supervisor.
    /// - `color`: the colour the user *set* (`PaneColor`), not the one shown
    ///   -- a supervisor's purple is not written.
    /// - `workersRefused`: the user keeps workers out of this pane.
    /// - `shielded`: the user put the pane out of every agent's reach.
    ///
    /// And one more of format 3 (task 1722), written right after `title`:
    ///
    /// - `titleChosen`: `title` is a name somebody chose for the pane
    ///   ("Change Terminal Title…", `set_surface_title`), not the last one
    ///   the program reported. Only a chosen title is given back when the
    ///   project opens (`ProjectPaneTitle.handBack`); a program's title is
    ///   the program's to say again. Written only with a title.
    case leaf(
        cwd: String, title: String, titleChosen: Bool, history: String, scrollback: String, bySupervisor: Bool,
        supervisorSeat: Bool, color: PaneColor, workersRefused: Bool, shielded: Bool,
        agent: ProjectAgent)
    /// Several terminals in one pane: one showing, the others behind it,
    /// a row of tabs over the pane to choose between them
    /// (`Project.Stack` in `src/Project.zig`).
    ///
    /// **`members` are `.leaf` nodes and nothing else, and there are at
    /// least two**: a stack takes the place of a pane, and one terminal in
    /// a pane is a `.leaf`. `shown` is the index of the one in front; the
    /// order is the order of the tabs. `ProjectFile.decode` never hands
    /// back a stack that is not this, and `encoded()` throws rather than
    /// write one (`ProjectFileError.badStack`) -- build one with `stacked`,
    /// which knows that one member is a leaf.
    case stack(shown: Int, members: [ProjectNode])
    case split(direction: Direction, ratio: Double, left: ProjectNode, right: ProjectNode)

    /// The node for a pane that holds `members`, the one at `shown` in
    /// front: that member itself when it is the only one, a stack of them
    /// when there are more, nil when there are none. `shown` past the end
    /// is the last.
    static func stacked(shown: Int, members: [ProjectNode]) -> ProjectNode? {
        guard let only = members.first else { return nil }
        guard members.count > 1 else { return only }
        return .stack(shown: min(max(shown, 0), members.count - 1), members: members)
    }

    /// Mirrors `Project.Direction` in `src/Project.zig`, which mirrors
    /// `SplitTree.Direction` in `SplitTree.swift`: `horizontal` means the
    /// children sit side by side (the divider between them is a vertical
    /// line). This is a naming trap inherited on purpose -- W1 aligned the
    /// core's naming with what Swift already had, so this does not get to
    /// "fix" it a second time.
    enum Direction: String, Codable {
        case horizontal
        case vertical
    }

    var leafCount: Int {
        switch self {
        case .leaf: return 1
        // Every terminal of a stack is one the person has.
        case .stack(_, let members): return members.reduce(0) { $0 + $1.leafCount }
        case .split(_, _, let left, let right): return left.leafCount + right.leafCount
        }
    }

    var scrollbackFilenames: [String] {
        switch self {
        case .leaf(_, _, _, _, let scrollback, _, _, _, _, _, _): return scrollback.isEmpty ? [] : [scrollback]
        case .stack(_, let members): return members.flatMap(\.scrollbackFilenames)
        case .split(_, _, let left, let right): return left.scrollbackFilenames + right.scrollbackFilenames
        }
    }
}

// MARK: - Errors

enum ProjectFileError: LocalizedError, Equatable, CustomStringConvertible {
    /// The file says it is of format `found`, later than
    /// `ProjectFile.formatVersion`: a newer build wrote it. **Not a damaged
    /// file, and never read as format 1** -- the file is whole, and what
    /// this build would make of it is a project with panes missing that the
    /// next save would put on disk.
    case tooNew(found: Int)
    /// A ratio or a frame holds a value that is not a finite number, which
    /// the file has no way to say.
    case notFinite
    /// A stack with fewer than two members, with a member that is not a
    /// pane, or whose `shown` is none of them. Refused rather than written
    /// as something else.
    case badStack

    var description: String {
        switch self {
        case .tooNew(let found):
            return "the project file is format \(found), and this build reads up to format \(ProjectFile.formatVersion): a later version of Polter wrote it"
        case .notFinite:
            return "a split's ratio or a window's frame is not a finite number"
        case .badStack:
            return "a stack has fewer than two members, a member that is not a pane, or shows one it does not have"
        }
    }

    /// So that a log line built from `localizedDescription` -- which is how
    /// a file left out of a listing is reported -- says the above rather
    /// than "The operation couldn't be completed". Not translated: nothing
    /// puts it in front of a person yet, and whatever does should.
    var errorDescription: String? { description }
}

// MARK: - Writing

extension ProjectFile {
    /// The bytes of this project as a format 4 file -- `emit` in
    /// `Project.zig`. **Written by hand rather than through `JSONEncoder`**:
    /// the three implementations have to write the same bytes, and
    /// `JSONEncoder` orders keys its own way, escapes `/`, and prints a
    /// double as Foundation pleases.
    func encoded() throws -> Data {
        var out = "{\"format\":\(Self.formatVersion),\"name\":"
        ProjectFileWriting.string(name, into: &out)
        out += ",\"saved_at\":\(savedAt)"
        out += ",\"root\":{\"kind\":\"moved-to-windows\"}"
        if let group, !group.isEmpty {
            out += ",\"group\":"
            ProjectFileWriting.string(group, into: &out)
        }
        if color != .none { out += ",\"color\":\"\(color.name)\"" }
        if let nextScrollback { out += ",\"next_scrollback\":\(nextScrollback)" }
        if !openedBySupervisor.isEmpty {
            out += ",\"opened_by_supervisor\":["
            for (i, name) in openedBySupervisor.enumerated() {
                if i > 0 { out += "," }
                ProjectFileWriting.string(name, into: &out)
            }
            out += "]"
        }
        out += ",\"windows\":["
        for (i, window) in windows.enumerated() {
            if i > 0 { out += "," }
            out += "{"
            if let frame = window.frame {
                out += "\"frame\":{\"origin\":\"\(frame.origin.rawValue)\""
                out += ",\"x\":" + (try ProjectFileWriting.number(frame.x))
                out += ",\"y\":" + (try ProjectFileWriting.number(frame.y))
                out += ",\"width\":" + (try ProjectFileWriting.number(frame.width))
                out += ",\"height\":" + (try ProjectFileWriting.number(frame.height))
                out += "},"
            }
            out += "\"front\":\(window.front),\"tabs\":["
            for (j, tab) in window.tabs.enumerated() {
                if j > 0 { out += "," }
                out += "{\"root\":"
                try ProjectFileWriting.node(tab.root, into: &out)
                ProjectFileWriting.field("title", tab.title, into: &out)
                out += "}"
            }
            out += "]}"
        }
        out += "]}"
        return Data(out.utf8)
    }
}

/// The rules of `Project.zig`'s module comment for writing a node, a string
/// and a number.
enum ProjectFileWriting {
    static func node(_ node: ProjectNode, into out: inout String) throws {
        switch node {
        case .leaf(
            let cwd, let title, let titleChosen, let history, let scrollback, let bySupervisor,
            let supervisorSeat, let color, let workersRefused, let shielded, let agent):
            out += "{\"kind\":\"leaf\""
            field("cwd", cwd, into: &out)
            field("title", title, into: &out)
            // A chosen name only with a name: chosen and empty is written
            // by no build, and read as a damaged file.
            if titleChosen && !title.isEmpty { out += ",\"title_chosen\":true" }
            field("history", history, into: &out)
            field("scrollback", scrollback, into: &out)
            if bySupervisor { out += ",\"by_supervisor\":true" }
            // Format 3's four marks, each only when it is not the default.
            if supervisorSeat { out += ",\"supervisor_seat\":true" }
            if color != .none { field("color", color.name, into: &out) }
            if workersRefused { out += ",\"workers\":\"refused\"" }
            if shielded { out += ",\"shielded\":true" }
            out += ",\"agent\":{\"kind\":"
            switch agent {
            case .unknown: out += "\"unknown\""
            case .none: out += "\"none\""
            case .agent(let role, let cli, let session, let supervisor):
                out += "\"agent\""
                field("role", role, into: &out)
                field("cli", cli, into: &out)
                field("session", session, into: &out)
                out += supervisor ? ",\"supervisor\":true" : ",\"supervisor\":false"
            }
            out += "}}"

        case .stack(let shown, let members):
            guard members.count >= 2, members.indices.contains(shown),
                  members.allSatisfy({ if case .leaf = $0 { return true } else { return false } })
            else { throw ProjectFileError.badStack }
            out += "{\"kind\":\"stack\",\"shown\":\(shown),\"members\":["
            for (i, member) in members.enumerated() {
                if i > 0 { out += "," }
                try self.node(member, into: &out)
            }
            out += "]}"

        case .split(let direction, let ratio, let left, let right):
            out += "{\"kind\":\"split\",\"direction\":\"\(direction.rawValue)\",\"ratio\":"
            out += try number(ratio)
            out += ",\"left\":"
            try self.node(left, into: &out)
            out += ",\"right\":"
            try self.node(right, into: &out)
            out += "}"
        }
    }

    /// `,"key":"value"`, or nothing when the value is empty.
    static func field(_ key: String, _ value: String, into out: inout String) {
        guard !value.isEmpty else { return }
        out += ",\"\(key)\":"
        string(value, into: &out)
    }

    /// The scalars between quotes, with `"` and `\` behind a backslash and
    /// everything below U+0020 as `\u00xx`. Nothing else is escaped.
    static func string(_ value: String, into out: inout String) {
        out += "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }

    /// The shortest decimal that reads back as `value`, written out in full:
    /// never an exponent, and no point on a whole value.
    ///
    /// `"\(value)"` already has the right digits -- it is the shortest text
    /// that reads back as the same double -- but not the right form: `1.0`
    /// for a whole value, `1e-07` for a small one. So the digits are taken
    /// from it and laid out again.
    static func number(_ value: Double) throws -> String {
        guard value.isFinite else { throw ProjectFileError.notFinite }
        var text = Substring("\(value)")
        let negative = text.hasPrefix("-")
        if negative { text = text.dropFirst() }

        var exponent = 0
        if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            exponent = Int(text[text.index(after: e)...]) ?? 0
            text = text[..<e]
        }
        let parts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let whole = String(parts[0])
        let fraction = parts.count > 1 ? String(parts[1]) : ""
        let digits = whole + fraction
        // Where the point goes among `digits`, counted from their left.
        let point = whole.count + exponent

        var integer: String
        var decimals: String
        if point <= 0 {
            integer = "0"
            decimals = String(repeating: "0", count: -point) + digits
        } else if point >= digits.count {
            integer = digits + String(repeating: "0", count: point - digits.count)
            decimals = ""
        } else {
            integer = String(digits.prefix(point))
            decimals = String(digits.dropFirst(point))
        }
        while integer.count > 1, integer.hasPrefix("0") { integer.removeFirst() }
        while decimals.hasSuffix("0") { decimals.removeLast() }
        return (negative ? "-" : "") + integer + (decimals.isEmpty ? "" : "." + decimals)
    }
}

// MARK: - Reading

extension ProjectFile {
    /// The format `data` says it is: 1 for a file with no `format` key.
    /// Throws `ProjectFileError.tooNew` for a later one than this build
    /// reads, and a decoding error for anything that is not a version.
    static func format(of data: Data) throws -> Int {
        let found = try JSONDecoder().decode(ProjectFileReading.Format.self, from: data).value
        guard found >= 1 else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "project format \(found) is not a format"))
        }
        guard found <= formatVersion else { throw ProjectFileError.tooNew(found: found) }
        return found
    }

    /// Read a project file of either format. Never half a project: a
    /// format 2 file missing anything format 2 always writes is an error,
    /// as is a split missing a child in either.
    static func decode(from data: Data) throws -> Self {
        // The format first, before anything is made of the rest: a file
        // from a later build is refused whole, not read for the keys this
        // build happens to share with it.
        let found = try format(of: data)
        let decoder = JSONDecoder()
        decoder.userInfo[ProjectFileReading.formatKey] = found
        return try decoder.decode(ProjectFileReading.File.self, from: data).file.puttingRight()
    }

    /// What `Project.zig`'s module comment says a read puts right: a
    /// snapshot name an earlier pane already has reads as none, and **when
    /// two or more panes say they are the supervisor, none of them is** --
    /// and the same, on its own, for two or more that say they are the
    /// supervisor's seat.
    func puttingRight() -> ProjectFile {
        var seen: Set<String> = []
        let supervisors = tabs.reduce(0) { $0 + $1.supervisorCount }
        let seats = tabs.reduce(0) { $0 + $1.seatCount }
        return ProjectFile(
            name: name,
            savedAt: savedAt,
            group: group,
            color: color,
            windows: windows.map { window in
                ProjectWindow(frame: window.frame, front: window.front, tabs: window.tabs.map {
                    ProjectTab(
                        root: $0.root.puttingRight(seen: &seen, demoting: supervisors > 1, unseating: seats > 1),
                        title: $0.title)
                })
            },
            nextScrollback: nextScrollback,
            openedBySupervisor: openedBySupervisor)
    }
}

extension ProjectNode {
    var supervisorCount: Int {
        switch self {
        case .leaf(_, _, _, _, _, _, _, _, _, _, let agent): return agent.isSupervisor ? 1 : 0
        case .stack(_, let members): return members.reduce(0) { $0 + $1.supervisorCount }
        case .split(_, _, let left, let right): return left.supervisorCount + right.supervisorCount
        }
    }

    /// How many panes say they are the supervisor's seat.
    var seatCount: Int {
        switch self {
        case .leaf(_, _, _, _, _, _, let seat, _, _, _, _): return seat ? 1 : 0
        case .stack(_, let members): return members.reduce(0) { $0 + $1.seatCount }
        case .split(_, _, let left, let right): return left.seatCount + right.seatCount
        }
    }

    /// Left before right, and a stack's members in their order, which is
    /// the order `seen` is filled in.
    fileprivate func puttingRight(seen: inout Set<String>, demoting: Bool, unseating: Bool) -> ProjectNode {
        switch self {
        case .leaf(
            let cwd, let title, let titleChosen, let history, let scrollback, let bySupervisor,
            let supervisorSeat, let color, let workersRefused, let shielded, var agent):
            let kept = scrollback.isEmpty || seen.insert(scrollback).inserted
            if demoting, case .agent(let role, let cli, let session, _) = agent {
                agent = .agent(role: role, cli: cli, session: session, supervisor: false)
            }
            return .leaf(
                cwd: cwd, title: title, titleChosen: titleChosen, history: history, scrollback: kept ? scrollback : "",
                bySupervisor: bySupervisor, supervisorSeat: supervisorSeat && !unseating,
                color: color, workersRefused: workersRefused, shielded: shielded, agent: agent)

        case .stack(let shown, let members):
            var put: [ProjectNode] = []
            for member in members {
                put.append(member.puttingRight(seen: &seen, demoting: demoting, unseating: unseating))
            }
            return .stack(shown: shown, members: put)

        case .split(let direction, let ratio, let left, let right):
            let first = left.puttingRight(seen: &seen, demoting: demoting, unseating: unseating)
            return .split(
                direction: direction, ratio: ratio, left: first,
                right: right.puttingRight(seen: &seen, demoting: demoting, unseating: unseating))
        }
    }
}

/// The decoding of a project file. Private to reading on purpose: the types
/// here decode by the format `ProjectFile.decode` found first, and a
/// `ProjectNode` decoded without being told which would have to guess.
enum ProjectFileReading {
    static let formatKey = CodingUserInfoKey(rawValue: "polter.project-file-format")!

    private static func format(_ decoder: Decoder) throws -> Int {
        guard let format = decoder.userInfo[formatKey] as? Int else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "a project file is read with ProjectFile.decode(from:), which says which format it is"))
        }
        return format
    }

    /// A key that, when it is there, has to be a string: JSON `null` and
    /// anything else is an error, and absent is empty.
    private static func strictString<K: CodingKey>(_ container: KeyedDecodingContainer<K>, _ key: K) throws -> String {
        container.contains(key) ? try container.decode(String.self, forKey: key) : ""
    }

    struct Format: Decodable {
        let value: Int

        private enum CodingKeys: String, CodingKey { case format }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // Present is a number, `null` included: only a file with no
            // such key is format 1.
            value = container.contains(.format) ? try container.decode(Int.self, forKey: .format) : 1
        }
    }

    struct File: Decodable {
        let file: ProjectFile

        private enum CodingKeys: String, CodingKey {
            case name
            case savedAt = "saved_at"
            case root
            case group
            case color
            case windows
            case nextScrollback = "next_scrollback"
            case openedBySupervisor = "opened_by_supervisor"
        }

        init(from decoder: Decoder) throws {
            let format = try ProjectFileReading.format(decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let name = try container.decode(String.self, forKey: .name)
            let savedAt = try container.decode(Int.self, forKey: .savedAt)
            let nextScrollback = try container.decodeIfPresent(Int.self, forKey: .nextScrollback)
            // Task 3491: format 4's list, by the one name a pane keeps for
            // life. A format 3 file has no such key, and one it does carry
            // is not this format's -- ignored, as `Project.zig` does. A
            // name this format does not write, or the same name twice, is
            // a damaged file.
            var openedBySupervisor: [String] = []
            if format >= 4, container.contains(.openedBySupervisor) {
                openedBySupervisor = try container.decode([String].self, forKey: .openedBySupervisor)
                var seen: Set<String> = []
                for name in openedBySupervisor {
                    guard ProjectScrollback.isSnapshotFilename(name), seen.insert(name).inserted else {
                        throw DecodingError.dataCorruptedError(
                            forKey: .openedBySupervisor, in: container,
                            debugDescription: "a pane name this format does not write, or the same name twice: '\(name)'")
                    }
                }
            }

            guard format >= 2 else {
                // One tab is one window with that tab in it; no `root` is a
                // project with nothing in it.
                let root = try container.decodeIfPresent(Node.self, forKey: .root)?.node
                file = .oneTab(name: name, savedAt: savedAt, root: root, nextScrollback: nextScrollback)
                return
            }

            let group = try ProjectFileReading.strictString(container, .group)
            // A colour this build does not name, `none` written out, or
            // `purple` is an error: read as no colour, the next save would
            // drop the one the user chose (task 1796). Before format 3
            // there was no such key.
            var color = PaneColor.none
            if format >= 3, container.contains(.color) {
                let word = try container.decode(String.self, forKey: .color)
                guard let named = ProjectTone.named(word) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .color, in: container, debugDescription: "no project colour is called '\(word)'")
                }
                color = named
            }
            file = ProjectFile(
                name: name,
                savedAt: savedAt,
                group: group.isEmpty ? nil : group,
                color: color,
                windows: try container.decode([Window].self, forKey: .windows).map(\.window),
                nextScrollback: nextScrollback,
                openedBySupervisor: openedBySupervisor)
        }
    }

    struct Window: Decodable {
        let window: ProjectWindow

        private enum CodingKeys: String, CodingKey { case frame, front, tabs }
        private enum TabKeys: String, CodingKey { case root, title }
        private enum FrameKeys: String, CodingKey { case origin, x, y, width, height }

        init(from decoder: Decoder) throws {
            let format = try ProjectFileReading.format(decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)

            var frame: ProjectFrame?
            if container.contains(.frame) {
                let f = try container.nestedContainer(keyedBy: FrameKeys.self, forKey: .frame)
                guard let origin = ProjectFrame.Origin(rawValue: try f.decode(String.self, forKey: .origin)) else {
                    throw DecodingError.dataCorruptedError(forKey: .origin, in: f, debugDescription: "unknown frame origin")
                }
                frame = ProjectFrame(
                    origin: origin,
                    x: try f.decode(Double.self, forKey: .x),
                    y: try f.decode(Double.self, forKey: .y),
                    width: try f.decode(Double.self, forKey: .width),
                    height: try f.decode(Double.self, forKey: .height))
            }

            var list = try container.nestedUnkeyedContainer(forKey: .tabs)
            var tabs: [ProjectTab] = []
            while !list.isAtEnd {
                let tab = try list.nestedContainer(keyedBy: TabKeys.self)
                // The tab's chosen name, new with format 3: absent is none;
                // an empty one is never written, so one read is a damaged
                // file, as is a name that is not text.
                var title = ""
                if format >= 3, tab.contains(.title) {
                    title = try tab.decode(String.self, forKey: .title)
                    guard !title.isEmpty else {
                        throw DecodingError.dataCorruptedError(
                            forKey: .title, in: tab, debugDescription: "a tab's chosen name is never written empty")
                    }
                }
                tabs.append(ProjectTab(root: try tab.decode(Node.self, forKey: .root).node, title: title))
            }
            let front = try container.decode(Int.self, forKey: .front)
            guard !tabs.isEmpty, front >= 0, front < tabs.count else {
                throw DecodingError.dataCorruptedError(
                    forKey: .front, in: container,
                    debugDescription: "a window has \(tabs.count) tab(s) and says tab \(front) is in front")
            }
            window = ProjectWindow(frame: frame, front: front, tabs: tabs)
        }
    }

    struct Node: Decodable {
        let node: ProjectNode

        private enum CodingKeys: String, CodingKey {
            case kind, cwd, title, history, scrollback, agent, direction, ratio, left, right
            case shown, members
            case bySupervisor = "by_supervisor"
            case supervisorSeat = "supervisor_seat"
            case color, workers, shielded
            case titleChosen = "title_chosen"
        }

        private enum AgentKeys: String, CodingKey { case kind, role, cli, session, supervisor }

        init(from decoder: Decoder) throws {
            let format = try ProjectFileReading.format(decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let kind = try container.decode(String.self, forKey: .kind)
            switch kind {
            case "leaf":
                // A `scrollback` that isn't a plain `<n>.snap` is read as absent,
                // not as an error: the core deletes a snapshot it can't decode, so
                // resolving an arbitrary path from a project file would let the
                // file delete things; and failing the whole decode would make one
                // bad field cost the user the entire project.
                let scrollback = try container.decodeIfPresent(String.self, forKey: .scrollback) ?? ""
                // A format 1 file never said, whatever keys it has.
                let agent = format >= 2 ? try Self.agent(container) : .unknown
                // New with format 3, and strict: a value this build does
                // not write is an error, never read as the default -- which
                // the next save would write over what the user set. A file
                // of an earlier format never has them, whatever keys it
                // carries; its seat is where the supervisor's agent was.
                let marks = format >= 3 ? try Self.marks(container) : nil
                let title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
                // New with format 3 and as strict as the marks: only `true`,
                // and only with a title -- chosen and nothing chosen is
                // written by no build.
                let titleChosen = format >= 3 ? try Self.onlyTrue(container, .titleChosen) : false
                if titleChosen && title.isEmpty {
                    throw DecodingError.dataCorruptedError(
                        forKey: .titleChosen, in: container, debugDescription: "'title_chosen' with no title")
                }
                node = .leaf(
                    cwd: try container.decodeIfPresent(String.self, forKey: .cwd) ?? "",
                    title: title,
                    titleChosen: titleChosen,
                    history: try container.decodeIfPresent(String.self, forKey: .history) ?? "",
                    scrollback: ProjectScrollback.isSnapshotFilename(scrollback) ? scrollback : "",
                    // New with format 2 and strict as the agent is: absent
                    // is false, anything but a boolean (`null` included)
                    // is an error.
                    bySupervisor: format >= 2 && container.contains(.bySupervisor)
                        ? try container.decode(Bool.self, forKey: .bySupervisor) : false,
                    supervisorSeat: marks?.seat ?? agent.isSupervisor,
                    color: marks?.marks.color ?? .none,
                    workersRefused: marks?.marks.workersRefused ?? false,
                    shielded: marks?.marks.shielded ?? false,
                    agent: agent)

            case "stack":
                // Format 1 has no such node. And nothing about a stack is
                // put right (`Project.zig`'s module comment says why):
                // fewer than two members, a member that is not a pane, or
                // a `shown` that is none of them is an error.
                guard format >= 2 else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .kind, in: container, debugDescription: "a format 1 project file has no stacks")
                }
                let members = try container.decode([Node].self, forKey: .members).map(\.node)
                let shown = try container.decode(Int.self, forKey: .shown)
                guard members.count >= 2, members.indices.contains(shown),
                      members.allSatisfy({ if case .leaf = $0 { return true } else { return false } })
                else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .members, in: container,
                        debugDescription: "a stack has \(members.count) member(s), not all of them panes, or shows number \(shown)")
                }
                node = .stack(shown: shown, members: members)

            case "split":
                // Both children are required. A split with only a `left` is
                // exactly the "half a tree" this format's reader (on every
                // platform) promises never to hand back, so a missing child
                // fails the whole decode -- the same as `Project.zig`'s
                // `parseNode`, which requires both before returning a node at
                // all rather than producing a lopsided one.
                node = .split(
                    direction: try container.decode(ProjectNode.Direction.self, forKey: .direction),
                    ratio: try container.decode(Double.self, forKey: .ratio),
                    left: try container.decode(Node.self, forKey: .left).node,
                    right: try container.decode(Node.self, forKey: .right).node)

            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .kind,
                    in: container,
                    debugDescription: "unknown project node kind '\(kind)'")
            }
        }

        /// A format 3 leaf's four marks. Each is written only when it is not
        /// the default, so absent is the default and anything but the one
        /// way it is written -- `false`, `"allowed"`, a colour this build
        /// does not name, `null` -- is an error.
        private static func marks(
            _ leaf: KeyedDecodingContainer<CodingKeys>
        ) throws -> (seat: Bool, marks: ProjectPaneMarks) {
            func onlyTrue(_ key: CodingKeys) throws -> Bool { try Self.onlyTrue(leaf, key) }
            var color = PaneColor.none
            if leaf.contains(.color) {
                let name = try leaf.decode(String.self, forKey: .color)
                guard let named = PaneColor(name: name) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .color, in: leaf, debugDescription: "no pane colour is called '\(name)'")
                }
                color = named
            }
            var refused = false
            if leaf.contains(.workers) {
                guard try leaf.decode(String.self, forKey: .workers) == "refused" else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .workers, in: leaf, debugDescription: "'workers' is written only as \"refused\"")
                }
                refused = true
            }
            return (try onlyTrue(.supervisorSeat),
                    ProjectPaneMarks(color: color, workersRefused: refused, shielded: try onlyTrue(.shielded)))
        }

        /// A key written only as `true`: absent is false, and anything else
        /// -- `false`, `null`, a number -- is an error.
        private static func onlyTrue(_ leaf: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> Bool {
            guard leaf.contains(key) else { return false }
            guard try leaf.decode(Bool.self, forKey: key) else {
                throw DecodingError.dataCorruptedError(
                    forKey: key, in: leaf, debugDescription: "'\(key.stringValue)' is written only as true")
            }
            return true
        }

        /// Strict where the rest of a leaf is not: these keys are new with
        /// format 2, so nothing older wrote them any other way.
        private static func agent(_ leaf: KeyedDecodingContainer<CodingKeys>) throws -> ProjectAgent {
            let container = try leaf.nestedContainer(keyedBy: AgentKeys.self, forKey: .agent)
            let kind = try container.decode(String.self, forKey: .kind)
            switch kind {
            case "unknown": return .unknown
            case "none": return .none
            case "agent":
                return .agent(
                    role: try ProjectFileReading.strictString(container, .role),
                    cli: try ProjectFileReading.strictString(container, .cli),
                    session: try ProjectFileReading.strictString(container, .session),
                    supervisor: try container.decode(Bool.self, forKey: .supervisor))
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .kind, in: container, debugDescription: "unknown agent kind '\(kind)'")
            }
        }
    }
}

// MARK: - Listing

enum ProjectListing {
    /// Decode each of `urls` as a project file, skipping any that can't be
    /// read or decoded.
    ///
    /// Skipping is deliberate and shared with the other ports -- a listing
    /// is an inventory for a picker, not a load, so one bad file shouldn't
    /// empty it (`list` in `src/Project.zig`, `list` in
    /// `windows/host/src/project.rs`). Changing it here alone would make
    /// the platforms disagree about which projects exist. What was wrong
    /// was the skip being silent: a project that disappears from the picker
    /// has to leave a trace somewhere, so every skip is handed to `skipped`
    /// -- a file from a later format with `ProjectFileError.tooNew`.
    static func decode(_ urls: [URL], skipped: (URL, Error) -> Void) -> [(url: URL, file: ProjectFile)] {
        urls.compactMap { url in
            do {
                return (url, try ProjectFile.decode(from: Data(contentsOf: url)))
            } catch {
                skipped(url, error)
                return nil
            }
        }
    }
}

// MARK: - Panes and stacks (a split tree <-> a project's tree)

extension ProjectNode {
    /// A split tree as a project's tree, each terminal made into a leaf by
    /// `leaf`. **A pane holding a stack is written as the stack**, every
    /// member in its order and the one it shows marked: the node alone
    /// knows only the shown one, and a project made of it would open with
    /// every terminal behind gone.
    ///
    /// Without a terminal, so that what decides which terminals go into
    /// the file is tested (`ProjectStackTests`);
    /// `capturing(_:in:scrollback:who:)` below is the same for live
    /// terminals.
    static func capturing<V>(
        _ node: SplitTree<V>.Node,
        in tree: SplitTree<V>,
        leaf: (V) -> ProjectNode
    ) -> ProjectNode {
        switch node {
        case .leaf(let view):
            guard let stack = tree.stack(of: view),
                  let shown = stack.members.firstIndex(where: { $0 === view }),
                  let node = stacked(shown: shown, members: stack.members.map(leaf)) else {
                return leaf(view)
            }
            return node

        case .split(let split):
            return .split(
                direction: Direction(split.direction),
                ratio: split.ratio,
                left: capturing(split.left, in: tree, leaf: leaf),
                right: capturing(split.right, in: tree, leaf: leaf))
        }
    }

    /// This tree as a split tree, each leaf made into a terminal by `make`
    /// -- a stack's members too, in their order, the one it showed shown.
    func building<V>(_ make: (ProjectNode) -> V) -> SplitTree<V> {
        var stacks: [SplitTree<V>.Stack] = []
        let root = building(make, stacks: &stacks)
        return SplitTree(root: root, zoomed: nil, stacks: stacks)
    }

    private func building<V>(_ make: (ProjectNode) -> V, stacks: inout [SplitTree<V>.Stack]) -> SplitTree<V>.Node {
        switch self {
        case .leaf:
            return .leaf(view: make(self))

        case .stack(let shown, let members):
            // The reader hands back no other stack; one made in code that
            // breaks the rule opens what it can show rather than nothing.
            guard members.count > 1, members.indices.contains(shown) else {
                return .leaf(view: make(members.first ?? self))
            }
            let views = members.map(make)
            stacks.append(.init(shown: views[shown].id, members: views))
            return .leaf(view: views[shown])

        case .split(let direction, let ratio, let left, let right):
            return .split(.init(
                direction: direction.splitTreeDirection(),
                ratio: ratio,
                left: left.building(make, stacks: &stacks),
                right: right.building(make, stacks: &stacks)))
        }
    }
}

extension ProjectNode.Direction {
    init<V>(_ direction: SplitTree<V>.Direction) {
        switch direction {
        case .horizontal: self = .horizontal
        case .vertical: self = .vertical
        }
    }

    func splitTreeDirection<V>() -> SplitTree<V>.Direction {
        switch self {
        case .horizontal: return .horizontal
        case .vertical: return .vertical
        }
    }
}

// MARK: - Where a restored pane starts

extension ProjectNode {
    /// The first directory this page names: a pane's saved `cwd`, in the
    /// order the file writes the panes -- a split's left before its right,
    /// a stack's members in their order. Nil when no pane here has one.
    ///
    /// This is the project's own directory as far as the file can say it:
    /// the format has no directory of its own, only the ones its panes are
    /// in (`Project.zig`'s module comment).
    var firstCwd: String? {
        switch self {
        case .leaf(let cwd, _, _, _, _, _, _, _, _, _, _):
            return cwd.isEmpty ? nil : cwd
        case .stack(_, let members):
            return members.lazy.compactMap(\.firstCwd).first
        case .split(_, _, let left, let right):
            return left.firstCwd ?? right.firstCwd
        }
    }

    /// The directory a restored pane's shell starts in: what the pane's own
    /// record says (`cwd`), and when it says nothing -- a save taken before
    /// the shell had reported where it was, or a file from before every
    /// leaf carried one -- what the rest of its page names, and failing that
    /// the directory this project's own file is in.
    ///
    /// **Never the process's directory.** A record with no `cwd` used to be
    /// left for the core's default, which is wherever Polter was launched
    /// from -- an accident of how the app was started, not something the
    /// project says (task 2042: a pane of "notes" came back in the
    /// directory the demo happened to be in). "Where does this shell start"
    /// has one answer from the project's own data in every case, and this
    /// is it.
    ///
    /// Call on the page's root -- the tree `materializing` was handed, which
    /// is where the fallback's other panes are -- not on a leaf: a leaf
    /// asked alone can only answer what it already has. A missing directory
    /// is still the core's to notice (`Exec.zig` falls back when it cannot
    /// be opened); this is about a record that names none at all.
    func startDirectory(forCwd cwd: String, projectFile: URL) -> String {
        if !cwd.isEmpty { return cwd }
        return firstCwd ?? projectFile.deletingLastPathComponent().path
    }
}

// MARK: - Capture (live surfaces -> data)

extension ProjectNode {
    /// Capture a live split tree's shape and each pane's `cwd`/`title`/
    /// `history` as portable data. Pure: reads the surfaces, doesn't touch
    /// them.
    ///
    /// `history` is whatever the core named this surface's capture file as
    /// (`view.historyFilename`, set once by `GHOSTTY_ACTION_HISTORY_FILENAME`
    /// -- see `Ghostty.App.historyFilename`), or empty when history capture
    /// was never on for this surface. Opaque either way: this apprt doesn't
    /// parse it, just carries it. An empty string round-trips fine per
    /// `Project.zig`'s reader (`history` is optional on every leaf).
    ///
    /// `scrollback` is asked once per leaf and returns the snapshot filename
    /// to record for that pane, or empty for none. It is the one non-pure
    /// part: `ProjectStore.save` passes a closure that looks up (or hands
    /// out) the pane's own snapshot name and may ask the core to write it.
    ///
    /// `who` is asked once per leaf too, and says who is working in that
    /// pane and whether the project's supervisor opened it. **Neither has a
    /// default**: a caller that left `who` out would be writing down an
    /// answer it never gave.
    ///
    /// `tree` is the tree `node` is in: a pane's stack is kept there, not
    /// in the node, and every terminal of it is captured
    /// (`capturing(_:in:leaf:)`).
    ///
    /// The user's marks (task 1699) are the terminal's: the colour and the
    /// workers from the core's last pane report, the shield from its last
    /// mark -- **except for a terminal opened from a file whose marks the
    /// core has not said back yet**, which writes the file's
    /// (`ProjectMarksHandBack`). The seat is said only of the terminal the
    /// supervisor is in now -- `who`'s `seat`, which is `ProjectLink.seat`
    /// for an open project (task 1831) -- and of any other "no" means
    /// "cannot tell"; `ProjectPages.saving` decides what is written.
    static func capturing(
        _ node: SplitTree<Ghostty.SurfaceView>.Node,
        in tree: SplitTree<Ghostty.SurfaceView>,
        scrollback: (Ghostty.SurfaceView) -> String,
        who: (Ghostty.SurfaceView, String) -> (agent: ProjectAgent, bySupervisor: Bool, seat: Bool)
    ) -> ProjectNode {
        capturing(node, in: tree) { view in
            // The name first: the pane's snapshot name is allocated by
            // `scrollback`, and a save that keeps the panes the supervisor
            // opened needs in in the same breath (task 3491).
            let name = scrollback(view)
            let who = who(view, name)
            let marks = view.projectMarksToSave
            let title = view.projectTitleToSave
            return .leaf(
                cwd: view.pwd ?? "",
                title: title.title,
                titleChosen: title.chosen,
                history: view.historyFilename ?? "",
                scrollback: name,
                bySupervisor: who.bySupervisor,
                supervisorSeat: who.seat,
                color: marks.color,
                workersRefused: marks.workersRefused,
                shielded: marks.shielded,
                agent: who.agent)
        }
    }
}

// MARK: - The user's marks, handed back (task 1699)

extension Ghostty.SurfaceView {
    private final class HandBackBox: NSObject {
        static var key = 0
        var value: ProjectMarksHandBack
        init(_ value: ProjectMarksHandBack) { self.value = value }
    }

    /// The marks the terminal says it has now.
    var projectMarksLive: ProjectPaneMarks {
        ProjectPaneMarks(
            color: poltergeistPaneColor, workersRefused: poltergeistWorkersRefused, shielded: poltergeistShielded)
    }

    /// The hand-back of a terminal opened from a file with marks, while the
    /// core has not yet said them back; nil for every other terminal.
    private var projectMarksHandBack: ProjectMarksHandBack? {
        get { (objc_getAssociatedObject(self, &HandBackBox.key) as? HandBackBox)?.value }
        set {
            objc_setAssociatedObject(
                self, &HandBackBox.key, newValue.map(HandBackBox.init), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    /// Give the terminal the marks `file` says its pane has, **at once
    /// after it is made**, with the same binding actions the menus send
    /// (`pane-color-interface.md` §7.2). A file that says nothing is not
    /// handed back: the terminal's own first report is then the truth.
    ///
    /// The count of pane reports is taken before the actions go: the core
    /// answers each in the same call, and what came before is the core's
    /// defaults, which a save must not take for the file's values.
    func handBackProjectMarks(_ file: ProjectPaneMarks) {
        let actions = file.handBack
        guard !actions.isEmpty, let surface else { return }
        var handBack = ProjectMarksHandBack(file: file, reportsBefore: poltergeistPaneReports)
        for action in actions where !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
            Ghostty.logger.warning("project mark hand-back failed action=\(action, privacy: .public)")
        }
        handBack.observe(projectMarksLive, reports: poltergeistPaneReports)
        projectMarksHandBack = handBack.settled ? nil : handBack
    }

    /// The title the terminal has now, and whether somebody chose it.
    var projectTitleLive: ProjectPaneTitle {
        .live(title: title, pinned: titleFromTerminal != nil)
    }

    private final class TitleHandBackBox: NSObject {
        static var key = 0
        var value: ProjectTitleHandBack
        init(_ value: ProjectTitleHandBack) { self.value = value }
    }

    private var projectTitleHandBack: ProjectTitleHandBack? {
        get { (objc_getAssociatedObject(self, &TitleHandBackBox.key) as? TitleHandBackBox)?.value }
        set {
            objc_setAssociatedObject(
                self, &TitleHandBackBox.key, newValue.map(TitleHandBackBox.init), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    /// Give the terminal the name the file says somebody chose for its
    /// pane (task 1722), **through the core**: `set_surface_title:` pins the
    /// core's own record of the title -- what `terminal_list` reads -- and
    /// comes back to this host as an explicit title (`setExplicitTitle`).
    /// A title nobody chose is not given back at all: it is the program's
    /// to say again.
    func handBackProjectTitle(_ file: ProjectPaneTitle) {
        guard let action = file.handBack, let surface else { return }
        if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
            Ghostty.logger.warning("project title hand-back failed")
        }
        let handBack = ProjectTitleHandBack(file: file)
        projectTitleHandBack = handBack.settled(projectTitleLive) ? nil : handBack
    }

    /// What a save writes of this terminal's title (`capturing`).
    var projectTitleToSave: ProjectPaneTitle {
        let live = projectTitleLive
        guard let handBack = projectTitleHandBack else { return live }
        if handBack.settled(live) { projectTitleHandBack = nil }
        return handBack.saved(live)
    }

    /// What a save writes of this terminal's marks (`capturing`).
    var projectMarksToSave: ProjectPaneMarks {
        let live = projectMarksLive
        guard var handBack = projectMarksHandBack else { return live }
        let saved = handBack.saved(live, reports: poltergeistPaneReports)
        handBack.observe(live, reports: poltergeistPaneReports)
        projectMarksHandBack = handBack.settled ? nil : handBack
        return saved
    }
}

// MARK: - Materialize (data -> live surfaces)

extension ProjectNode {
    /// Rebuild live surfaces from this node -- each leaf spins up a real
    /// terminal process at its saved `cwd` (or the shell's default when
    /// `cwd` no longer exists; `Exec.zig` already falls back rather than
    /// failing, see `if (std.Io.Dir.cwd().access(...))` in
    /// `src/termio/Exec.zig`). The result is ready to hand to
    /// `TerminalController(withSurfaceTree:)`, every terminal of a stack
    /// included and the one it showed in front (`building`).
    ///
    /// `scrollback` is where this project's snapshots live (see
    /// `ProjectScrollback.directory`) and the project they belong to; nil
    /// restores no scrollback at all.
    ///
    /// `area` is what the page's split tree will be laid out in, when the
    /// caller knows it; each terminal is then created at the size its pane
    /// will have (`ProjectPaneSizes`), which is the size its scrollback is
    /// restored at (#47). **No default**: nil is an answer -- "not known",
    /// and the terminals start at the core's placeholder -- and a caller
    /// has to give it.
    ///
    /// `projectFile` is the file this page was read from, which a pane whose
    /// own record names no directory falls back to the directory of
    /// (`startDirectory`). A property of the project rather than of any one
    /// page's tree, so **no default** too.
    func materializing(
        _ app: ghostty_app_t,
        scrollback project: ProjectScrollback.Location?,
        area: ProjectPageArea?,
        projectFile: URL
    ) -> SplitTree<Ghostty.SurfaceView> {
        let sizes = area.map { area in
            ProjectPaneSizes.sizes(of: self, in: area.size, framed: area.framed).map { size in
                size.map { ProjectPaneSizes.pixels($0, scale: area.scale) }
            }
        }
        var next = 0
        return building { node in
            defer { next += 1 }
            let size = sizes.flatMap { next < $0.count ? $0[next] : nil }
            return node.surface(app, scrollback: project, pixelSize: size, page: self, projectFile: projectFile)
        }
    }

    private func surface(
        _ app: ghostty_app_t,
        scrollback project: ProjectScrollback.Location?,
        pixelSize: (width: UInt32, height: UInt32)?,
        page: ProjectNode,
        projectFile: URL
    ) -> Ghostty.SurfaceView {
        switch self {
        // Who was in the pane is not acted on here: a restored pane is a
        // terminal in the right place, and starting an agent in it is a
        // decision for whoever opens the project.
        case .leaf(
            let cwd, let title, let titleChosen, let history, let scrollback, _, _, let color, let workersRefused,
            let shielded, _):
            var config = Ghostty.SurfaceConfiguration()
            // Always one, from the project's own data (`startDirectory`):
            // a record that names no directory is not left for the core's
            // default, which is the process's directory.
            config.workingDirectory = page.startDirectory(forCwd: cwd, projectFile: projectFile)
            // Passed through opaquely -- see `SurfaceConfiguration.historyRestore`.
            // The core decides what it means per shell once it knows which
            // shell this pane is running (`Exec.zig`, after shell detection).
            if !history.isEmpty { config.historyRestore = history }
            // No existence check here, deliberately: a missing, stale or
            // corrupt snapshot is the core's to handle (it starts an empty
            // terminal and deletes the file), and checking here would only
            // add a second, racier opinion about the same file.
            if let project, !scrollback.isEmpty {
                config.scrollbackRestore = project.directory.appendingPathComponent(scrollback).path
            }
            config.pixelSize = pixelSize
            let view = Ghostty.SurfaceView(app, baseConfig: config)
            // The user's marks go back to the core before anything else can
            // happen to the terminal -- a save included (task 1699). The seat
            // is not handed back: it is the project's own mark, which the
            // core is told through `ProjectLinker`.
            view.handBackProjectMarks(ProjectPaneMarks(color: color, workersRefused: workersRefused, shielded: shielded))
            // A name somebody chose goes back pinned, through the core
            // (task 1722, issue #9). A title the program reported is **not**
            // given back: it is the program's to say again, and given back
            // as the pane's title it was what a chosen one had to outrank.
            view.handBackProjectTitle(ProjectPaneTitle(title: title, chosen: titleChosen))
            // The pane keeps the snapshot name it was saved under, so its
            // next save writes the same file wherever the pane has moved to --
            // and from now on the core keeps that file up to date. This is
            // the restored pane's journal: it has none yet, so this starts
            // one, and its first write rewrites the file from what was just
            // restored.
            if let project, !scrollback.isEmpty {
                view.journalScrollback(.init(project: project.key, filename: scrollback), in: project.directory)
            }
            return view

        case .split, .stack:
            preconditionFailure("building makes a terminal of a leaf and nothing else")
        }
    }
}
