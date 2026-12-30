import AppKit
import GhosttyKit
import OSLog
import WebKit

/// A file being previewed, in the same web view shell a plugin's settings
/// page is served in (task 2628, #2140 M1; `polter-artifacts/2145/PLAN.md`
/// §2.1 and §3.2).
///
/// **The shell is `WebViewShell`'s** -- a non-persistent store, one origin per
/// page, no network twice over, no navigation away, no new windows -- and the
/// reasons are in that file's header. What is here is what a *preview* is: the
/// nine calls `window.polter` carries, and where the bytes come from.
///
/// # Where the bytes come from
///
/// **Never from a path this file worked out.** A preview is served over
/// `polter-file://<token>/<rel>`; the token is a capability the core minted for
/// one workdir and one scope (`src/poltergeist/files/Tickets.zig`, task 2573),
/// and every request -- the page itself, an `<img>`, a `read` -- goes back
/// through `ghostty_app_files` to the core's `files_resolve(token, rel)`, which
/// judges `rel` against *that ticket* again and answers the real path, or a
/// refusal. This file reads only the path it was given. Which ticket and which
/// `rel` a URL means is `PreviewRoutes`'s, the same rule the Windows host runs
/// (`windows/preview-route`), and they are held to one table
/// (`test/fixtures/preview-routes.tsv`).
///
/// # What the page can reach
///
/// `window.polter` with the nine calls `PreviewCall` names: `info`, `read`,
/// `readRel`, `openPath`, `watch`, `look`, `propose`, `dirty`, `confirmSave`.
/// **There is no `write`, no `create`, no `delete`, no `rename`, no `exec`,
/// no `fetch`.** Writing happens only through the core's `files_commit`, and
/// only once the person has chosen in this host's own dialog: `propose` hands
/// the text over, and `confirmSave` names a proposal the core already made --
/// it cannot carry text, a path or a version of its own.
///
/// # Why the settings page's scheme is not registered here
///
/// A preview shows one file, and the file previewed is somebody's document,
/// not a plugin: there is no plugin page to load and no `ui/` to read. So the
/// only scheme this view serves, and the only one it will navigate to, is its
/// own. The shell compiles its content rule list from exactly that list, so
/// "what this page may be served from" and "what it may load" are one answer
/// rather than two that can drift.
@MainActor
final class PreviewBridge: NSObject {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier!,
        category: "preview")

    /// The ticket this view is showing. **The whole of what the host knows
    /// about the file**: it cannot be turned into a path here, and nothing
    /// here tries.
    let token: String

    /// The plugin page that shows this file, when the core said which plugin
    /// answers for it and where that plugin's page is (task 2779 S7B, the
    /// contract in #2789).
    ///
    /// **`nil` is "no plugin page", and it is never guessed at.** A file no
    /// plugin claims, a match whose location fields the core did not send,
    /// and a `browser` plugin all leave this nil -- and with it nil the view
    /// loads the ticket's own file, which is what a preview was before
    /// plugins could claim one.
    let pluginPage: PreviewPluginPage.Location?

    /// Told when the page says there are unsaved changes, so the host can draw
    /// its own "you have unsaved changes" question. Nothing is written.
    var onDirty: ((Bool) -> Void)?

    /// Told when the page asks for another file in the same slot. The host
    /// switches the preview; this view does not move its own anchor.
    var onOpen: ((String) -> Void)?

    /// One proposal this preview made, as the **core** described it. The
    /// page may ask for one of these to be written; it may not name a
    /// proposal this bridge did not issue, and it cannot supply the text,
    /// the path or the version -- those are the core's (task 3493).
    private struct SaveRecord {
        let facts: PreviewSave.Facts
        let added: Int
        let removed: Int
        let changed: Int
        /// The file's own name, for the host's question. From `info`, which
        /// is the only answer that carries it.
        let name: String
        /// The version the page proposed against. **Bound at the question**:
        /// a ticket whose base has moved since the proposal (a write
        /// elsewhere, a rebase) is not the ticket this proposal belongs to,
        /// and the core's version check at propose is repeated here so the
        /// host can say so before it calls commit.
        let baseVersion: String
    }

    /// Bounded like the core's own four proposals. An id is spent by its
    /// commit and dropped; one that is never committed is dropped here when
    /// the map outgrows what a session can plausibly have open.
    private var saveRecords: [String: SaveRecord] = [:]
    private var lastInfoName = ""

    /// How many times **this bridge** saw the core answer `written`. The
    /// page's boolean is a completion signal, not the authorization: a page
    /// that said true without a write would clear a tab and leave text
    /// behind, so the host requires its own count to have moved too.
    private var writes = 0

    /// The live bridges, by ticket. **The leave-before-save seam**
    /// (`ControlRoomWorkdirsPage.saveCurrent`, task 3492) holds a ticket and
    /// not this object, and the text to save lives in the page, not here.
    /// The registry is weak, so a closed preview is not kept alive by it.
    @MainActor private final class WeakBridge {
        weak var bridge: PreviewBridge?
        init(_ bridge: PreviewBridge) { self.bridge = bridge }
    }
    private static var live: [String: WeakBridge] = [:]

    /// The bridge showing `token`, if its view still exists.
    static func liveBridge(forToken token: String) -> PreviewBridge? {
        guard let box = live[token] else { return nil }
        guard let bridge = box.bridge else {
            live.removeValue(forKey: token)
            return nil
        }
        return bridge
    }

    /// **Ask the page to run its own Save** and report whether the core
    /// wrote the file. It is not a second write path: `__polterSave` uses
    /// the same `propose`/`confirmSave` calls as the page's button, and the
    /// native confirmation is in that path. The host only waits for the
    /// boolean before it lets the page go (task 3492's seam).
    func savePage(_ done: @escaping (Bool) -> Void) {
        guard mayEdit() else {
            done(false)
            return
        }
        let before = writes
        view().callAsyncJavaScript(
            "return await window.__polterSave();",
            arguments: [:],
            in: nil,
            in: .page
        ) { [weak self] result in
            // **Both the page's word and the host's own record.** `true`
            // from the page is necessary and not sufficient: the core's
            // `written` seen by `confirmSave` on this bridge is what makes
            // it a write.
            let said = (try? result.get()) as? Bool ?? false
            let wrote = self.map { $0.writes > before } ?? false
            done(said && wrote)
        }
    }

    /// The shell, made on the first ask and kept. ⚠️ `WKWebView`'s delegates
    /// are **weak**: a shell nobody holds is a shell whose delegates are
    /// deallocated before the page loads, which looks exactly like "no
    /// delegate was ever set" -- links navigate the view away and `window.open`
    /// gets a window.
    private var shell: WebViewShell.Shell<PreviewBridge>?

    /// `browser` is the matched `render: browser` mode: the ticket's own file
    /// in a view with scripts and network allowed and **no `window.polter`**.
    /// The shell that injects the bridge is never used for it.
    let browser: Bool

    init(
        token: String,
        pluginPage: PreviewPluginPage.Location? = nil,
        browser: Bool = false
    ) {
        self.token = token
        self.pluginPage = pluginPage
        self.browser = browser
        super.init()
        Self.live[token] = WeakBridge(self)
    }

    /// The web view for this file, making the shell the first time.
    func view() -> WKWebView {
        if let shell { return shell.view }
        let made = WebViewShell.Shell(self)
        shell = made
        return made.view
    }
}

// MARK: What the shell has to be told

extension PreviewBridge: WebViewShell.Page {
    static var scheme: String { PreviewRoutes.scheme }
    static var handlerName: String { "polter" }
    static var bridgeScript: String { Self.previewBridgeScript }

    /// The plugin's own page, when there is one: the same web view, the same
    /// nine calls, and the page is the one the plugin shipped. Its resources
    /// come over `PreviewPluginPage.scheme`, which is the second scheme this
    /// page declares; the ticket's bytes still come through `window.polter`
    /// and never over a URL.
    var extraSchemes: [String] { pluginPage == nil ? [] : [PreviewPluginPage.scheme] }

    /// What the view loads: **the plugin's page when the core named one, and
    /// the ticket's own file otherwise.**
    ///
    /// ⚠️ **The plugin page is an absolute path the core gave**, fenced at
    /// serve time (`PreviewPluginPage.fencedFile`) to the plugin's own
    /// directory. Nothing here builds a path from the plugin's key -- the
    /// whole reason `pluginPage` is a value the core sent rather than
    /// something worked out from a name is that a host guessing where a
    /// plugin lives is a host reading whatever is at the guess.
    var entryURL: URL? {
        if let pluginPage { return pluginPage.url }
        // The ticket's own file: an empty `rel` is the anchor
        // (`Tickets.resolve`), which is what previewing a file means.
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = token
        components.path = "/"
        return components.url
    }

    /// Per ticket rather than per shell: this policy names the one origin a
    /// preview may load from, and a settings page has no ticket to name. The
    /// text is `PreviewRoutes.policy`'s so the mac and Windows hosts send the
    /// same one.
    ///
    /// ⚠️ **A plugin page's policy is `PreviewPluginPage.policy`, and the
    /// difference is deliberate.** The ticket's policy names
    /// `polter-file://<token>` because a previewed file's own `<img src>` is
    /// a request for a ticket path. A plugin page's resources are its own
    /// directory's, and it must not be able to name the ticket's route at
    /// all -- that would be a second way for the page to read a file, past
    /// the nine calls that are the whole surface.
    var policy: String {
        pluginPage == nil ? PreviewRoutes.policy(token: token) : PreviewPluginPage.policy
    }

    /// What the page finds on `window`.
    ///
    /// `postMessage` to a reply handler returns a promise, so the bridge is a
    /// list of one-line calls with no message ids or pending tables to get
    /// wrong -- the shape `PluginPage.swift`'s bridge has. Frozen and
    /// non-configurable so a dependency that runs later cannot quietly replace
    /// it with something that logs what it is handed.
    ///
    /// ⚠️ **The nine names are `PreviewCall`'s, and this is JavaScript.** The
    /// host refuses anything else at the one name it posts to
    /// (`PreviewCall.parse` is the whole surface), so a call named here and not
    /// there comes back `no such call` rather than being lost; the route
    /// tests hold both sides of the wire to the same nine.
    /// ⚠️ **`PreviewBridge.handlerName`, not `Self.handlerName`.** This is a
    /// *stored* property, and a covariant `Self` cannot be referenced from a
    /// stored property's initializer (`error: covariant 'Self' type cannot be
    /// referenced from a stored property initializer`) -- the interpolation is
    /// run when the type's stored properties are set up, before `Self` means
    /// this type. `PluginPage.swift`'s script names its own type for the same
    /// reason. **Not written as a literal**, though that would also compile:
    /// the handler name is registered from `handlerName`, so a literal here
    /// would be a second copy of it that can drift -- and the day it drifts,
    /// the page posts to a handler nobody registered and gets silence.
    private static let previewBridgeScript = """
    (function () {
      // The top frame only: a page that frames something else does not get to
      // hand the bridge to whatever it framed.
      if (window.top !== window) return;
      const post = (method, argument) =>
        window.webkit.messageHandlers.\(PreviewBridge.handlerName)
          .postMessage({ method: method, argument: argument === undefined ? null : argument });

      Object.defineProperty(window, "polter", {
        value: Object.freeze({
          // -> what the core says the file is
          info: () => post("info"),
          // ({offset, length}) -> {base64, size, truncated}
          read: (offset, length) => post("read", { offset: offset || 0, length: length || 0 }),
          // ({rel, offset, length}) -> the same, for a file in the ticket's range
          readRel: (rel, offset, length) =>
            post("readRel", { rel: rel, offset: offset || 0, length: length || 0 }),
          // ({rel}) -> the host switches the preview, on the core's answer
          openPath: (rel) => post("openPath", { rel: rel }),
          // (cb) -> true. The host calls back when the file changes.
          watch: (cb) => post("watch", { cb: true }).then((ok) => {
            window.__polterWatch = cb;
            return ok;
          }),
          // -> {dark, colours, size, radius}
          look: (options) => post("look", options),
          // ({fullText, baseVersion}) -> what the core would write. **Not a write.**
          propose: (fullText, baseVersion) =>
            post("propose", { fullText: fullText, baseVersion: baseVersion }),
          // (bool) -> true. The host keeps this; nothing is written.
          dirty: (yes) => post("dirty", { dirty: !!yes }),
          // (proposalId) -> {status}. **The host asks the person**, and only
          // a proposal the core made for this ticket can be named. The page
          // never writes; it cannot pass text, a path or a version here.
          confirmSave: (proposalId) => post("confirmSave", { proposalId: proposalId }),
        }),
        writable: false,
        configurable: false,
        enumerable: true,
      });
    })();
    """
}

// MARK: The nine calls

extension PreviewBridge: WKScriptMessageHandlerWithReply {
    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        MainActor.assumeIsolated {
            guard let body = message.body as? [String: Any],
                  let method = body["method"] as? String
            else {
                replyHandler(nil, "malformed call")
                return
            }
            let argument = body["argument"] as? [String: Any] ?? [:]

            // **`PreviewCall.parse` is the whole surface.** A method that is
            // not one of the nine gets `no such call` back, so an author who
            // guessed finds out instead of waiting on a promise that never
            // settles -- and there is no case for `write` or `delete` to fall
            // into, because there is none to give them.
            guard let call = PreviewCall.parse(method) else {
                replyHandler(nil, "no such call: \(method)")
                return
            }

            switch ask(call, argument) {
            case .success(let value):
                replyHandler(value, nil)
            case .failure(let why):
                // The core's own words, handed to the page: a page that asked
                // for something it may not have should hear "no", not wait.
                Self.logger.info(
                    "preview \(self.token, privacy: .public): \(method, privacy: .public) refused: \(why.message, privacy: .public)")
                replyHandler(nil, why.message)
            }
        }
    }

    /// One of the nine calls, answered.
    private func ask(_ call: PreviewCall, _ argument: [String: Any]) -> Result<Any, CoreFailure> {
        switch call {
        // What the file is, reread on every ask rather than kept, so a file
        // that changed under the preview is not described by what it was.
        case .info:
            let answer = resolve("")
            // The file's own name, for the write question. It is the only
            // answer that carries it, and a question that named no file
            // would be a question about nothing.
            if case .success(let value) = answer,
               let object = value as? [String: Any],
               let name = object["name"] as? String {
                lastInfoName = name
            }
            return answer

        case .read, .readRel:
            // An empty `rel` is the ticket's own file: `read` and `readRel`
            // are one call, and which file it is about is the only difference.
            // A `readRel` with no path is refused rather than read as the
            // anchor -- the page asked about a different file and would
            // silently be handed this one.
            if call == .readRel, argument["rel"] as? String == nil {
                return .failure(.refused("readRel needs a path"))
            }
            let resolved: [String: Any]
            switch resolvedObject(call == .read ? "" : (argument["rel"] as? String ?? "")) {
            case .success(let object): resolved = object
            case .failure(let why): return .failure(why)
            }
            let offset = max(0, argument["offset"] as? Int ?? 0)
            let length = argument["length"] as? Int ?? 0
            let want = length <= 0 ? PreviewRoutes.readMax : min(length, PreviewRoutes.readMax)
            return read(resolved, offset: offset, length: want)

        // **The host switches the preview; the page does not read a path.**
        // The `rel` goes to the core like any other, so a file outside this
        // ticket's scope is refused here as it would be in an `<img>`.
        case .openPath:
            guard let rel = argument["rel"] as? String else {
                return .failure(.refused("openPath needs a path"))
            }
            switch resolvedObject(rel) {
            case .failure(let why):
                return .failure(why)
            case .success(let resolved):
                onOpen?(rel)
                return .success(["path": resolved["path"] as? String ?? "", "opened": true])
            }

        // Registered for the page; what happens when the file moves is the
        // host's, and it is the host that drives it.
        case .watch:
            Self.logger.debug("preview \(self.token, privacy: .public): the page wants a watch")
            return .success(["watching": true])

        // Colour tokens, the face and the sizes, from where the host's own
        // windows get them, so a preview and the window around it do not
        // disagree about a colour.
        case .look:
            var look = PreviewRoutes.look(
                dark: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
                // Never below the menu font: the rule the whole app holds to,
                // and the reason this is asked of the system rather than
                // written down.
                menuPointSize: SettingsFont.minimumPointSize,
                fonts: [
                    "ui": NSFont.systemFont(ofSize: ControlRoomLook.Font.body).fontName,
                    "mono": NSFont.monospacedSystemFont(
                        ofSize: ControlRoomLook.Font.body, weight: .regular).fontName,
                ])
            if pluginPage?.key == "view-markdown" {
                let key = "preview.markdown.outlineVisible"
                if let visible = argument["markdownOutlineVisible"] as? Bool {
                    UserDefaults.standard.set(visible, forKey: key)
                }
                look["markdownOutlineVisible"] = UserDefaults.standard.object(forKey: key) as? Bool ?? true
            }
            return .success(look)

        // **Not a write.** The text goes to the core, which works out what
        // would be written; `files_commit` is a separate call, made only once
        // the person has chosen on the host's change screen.
        case .propose:
            // **The first door: only an editor may even propose.** The core
            // bound the ticket to the matched plugin that declared `edits`;
            // this host loaded that plugin's page, and the key here must be
            // the key on the ticket. A read-only preview holding a ticket is
            // refused here, before the native confirmation is reached.
            guard mayEdit() else {
                return .failure(.refused("this preview is read-only"))
            }
            guard let fullText = argument["fullText"] as? String else {
                return .failure(.refused("propose needs the text"))
            }
            do {
                let answer = try askCore("files_propose", [
                    "token": token,
                    "full_text": fullText,
                    "base_version": argument["baseVersion"] as? String ?? "",
                ])
                // **The host's record, not the page's word.** The dialog's
                // counts and the two blockers are read out of the core's own
                // proposal; a page that could describe its own change could
                // describe a different one from what would be written.
                if let id = answer["proposal_id"] as? String,
                   let record = Self.saveRecord(
                       answer,
                       name: lastInfoName,
                       baseVersion: argument["baseVersion"] as? String ?? "") {
                    saveRecords[id] = record
                    // The core keeps four proposals per ticket; a session
                    // that proposes and never commits must not grow this
                    // map without bound.
                    while saveRecords.count > 8, let oldest = saveRecords.keys.first {
                        saveRecords.removeValue(forKey: oldest)
                    }
                }
                return .success(answer)
            } catch let failure as CoreFailure {
                return .failure(failure)
            } catch {
                return .failure(.refused("the core could not answer"))
            }

        // Whether there are unsaved changes. The host keeps its own copy for
        // its "you have unsaved changes" question; nothing is written.
        case .dirty:
            let dirty = argument["dirty"] as? Bool ?? false
            onDirty?(dirty)
            return .success(["dirty": dirty])

        // **The host's own question, and only about a proposal it recorded.**
        // A proposal id is not a capability a page can invent: an id this
        // bridge did not issue is refused, and the text, the path and the
        // version are the core's, not the page's. The two blockers are
        // checked before the question so a dialog never offers a Write the
        // core would refuse; a disk that moves between the question and the
        // write comes back `changed`, and nothing is written.
        case .confirmSave:
            guard mayEdit() else {
                return .failure(.refused("this preview is read-only"))
            }
            guard let id = argument["proposalId"] as? String,
                  let record = saveRecords[id]
            else {
                return .failure(.refused("that proposal is not this preview's"))
            }
            switch PreviewSave.before(record.facts) {
            case .refuse(let why):
                return .success(["status": "blocked", "why": why.rawValue])
            case .ask:
                break
            }
            // **The version this proposal was made against, asked again.**
            // The core's proposal is against the ticket's base; if that base
            // has moved since, this is not the same ticket the page holds,
            // and the person is not asked to write it.
            do {
                let now = try askCore("files_resolve", ["token": token, "rel": ""])
                if let version = now["version"] as? String, version != record.baseVersion {
                    return .success(["status": "blocked", "why": "version"])
                }
            } catch let failure as CoreFailure {
                return .failure(failure)
            } catch {
                return .failure(.refused("the core could not answer"))
            }
            guard askPerson(record) == .write else {
                return .success(["status": "cancelled"])
            }
            let answer: [String: Any]
            do {
                answer = try askCore("files_commit", [
                    "proposal_id": id,
                    "choices": [],
                    "restore_gone": false,
                ])
            } catch let failure as CoreFailure {
                return .failure(failure)
            } catch {
                return .failure(.refused("the core could not answer"))
            }
            switch PreviewSave.after(.write, status: answer["status"] as? String) {
            case .written:
                writes += 1
                saveRecords.removeValue(forKey: id)
                return .success(answer)
            case .retry:
                // Nothing was written. The core handed back a proposal
                // against the disk as it now is, under a new id.
                saveRecords.removeValue(forKey: id)
                if let next = answer["proposal"] as? [String: Any],
                   let nextId = next["proposal_id"] as? String,
                   let nextRecord = Self.saveRecord(
                       next, name: record.name, baseVersion: record.baseVersion) {
                    saveRecords[nextId] = nextRecord
                }
                return .success(answer)
            case .failed:
                return .success(answer)
            }
        }
    }
}

// MARK: Serving the ticket's files, and nothing beside them

extension PreviewBridge: WKURLSchemeHandler {
    nonisolated func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        MainActor.assumeIsolated { serve(task) }
    }

    nonisolated func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        // Everything is resolved and answered in one go, so there is nothing
        // in flight to cancel.
    }

    /// Serve one request the page made.
    ///
    /// **Two schemes, two kinds of bytes, and they are judged by different
    /// rules.** Which one a request is on is the first thing decided, because
    /// the rule that makes the ticket safe (the core judges every path
    /// against the ticket) is not the rule that makes a plugin page safe (the
    /// path must resolve inside the one directory the core named) -- and a
    /// request that fell through to the other rule would be reading under a
    /// fence nobody put there.
    private func serve(_ task: WKURLSchemeTask) {
        guard let url = task.request.url else {
            fail(task, status: 403)
            return
        }
        if url.scheme == PreviewPluginPage.scheme {
            servePluginPage(task, url)
            return
        }
        serveTicket(task, url)
    }

    /// Serve one request the plugin's own page made, out of the plugin's own
    /// directory and nowhere else.
    ///
    /// ⚠️ **The authority has to be *this* plugin's key.** A page asking for
    /// `polter-plugin-page://other/…` is asking for somebody else's
    /// installed directory, and this view was never given that plugin.
    private func servePluginPage(_ task: WKURLSchemeTask, _ url: URL) {
        guard let page = pluginPage, url.host == page.key, url.user == nil, url.password == nil,
              url.port == nil, url.query == nil, url.fragment == nil,
              // Percent-escapes are decoded before the fence looks at the
              // path: `%2e%2e` is `..` and a fence that checked the raw
              // string would let it past.
              let decoded = url.path.removingPercentEncoding,
              let file = PreviewPluginPage.fencedFile(root: page.root, path: decoded)
        else {
            Self.logger.warning(
                "preview \(self.token, privacy: .public): a plugin page request was refused for its scheme, host or path")
            fail(task, status: 403)
            return
        }
        guard let data = try? Data(contentsOf: file) else {
            fail(task, status: 403)
            return
        }
        reply(task, url, data: data, type: PreviewPluginPage.contentType(of: file),
              policy: PreviewPluginPage.policy)
    }

    /// Serve one request the page made over `polter-file://`.
    ///
    /// **The route says which ticket and which `rel`; the core says whether and
    /// where.** Nothing here builds a path, and there is no branch in which it
    /// could: it hands `(token, rel)` to the core's `files_resolve` and writes
    /// what came back.
    private func serveTicket(_ task: WKURLSchemeTask, _ url: URL) {
        guard case .success(let route) = PreviewRoutes.resolve(url.absoluteString),
              // A page may only ask about the ticket it was served from: a
              // second token in the URL is another file's capability, and this
              // view was never given it.
              route.token == token
        else {
            Self.logger.warning(
                "preview \(self.token, privacy: .public): a request was refused for its route or its ticket")
            fail(task, status: 403)
            return
        }

        guard let resolved = try? askCore("files_resolve", ["token": token, "rel": route.rel]),
              let path = resolved["path"] as? String,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path))
        else {
            fail(task, status: 403)
            return
        }

        reply(task, url, data: data, type: PreviewRoutes.contentType(of: path),
              policy: browser ? "" : PreviewRoutes.policy(token: token))
    }

    /// One answer, in the shape both schemes send: the bytes, what they are,
    /// the policy, and the three headers a page served out of somebody's own
    /// directory wants.
    private func reply(
        _ task: WKURLSchemeTask, _ url: URL, data: Data, type: String, policy: String
    ) {
        var headers: [String: String] = [
            "Content-Type": type,
            "Content-Length": String(data.count),
            // The page is one ticket's, served to one web view. Nothing
            // should be reading it from anywhere else.
            "Cache-Control": "no-store",
        ]
        if !policy.isEmpty { headers["Content-Security-Policy"] = policy }
        headers["Access-Control-Allow-Origin"] = "null"
        headers["X-Content-Type-Options"] = "nosniff"
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )

        guard let response else {
            task.didFailWithError(CocoaError(.fileReadUnknown))
            return
        }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    /// A refusal, as a status and no body. **Named with its status rather than
    /// answered as an empty file**: a page that asked for something it may not
    /// have should be able to tell "no" from "it is empty", and a 200 with
    /// nothing in it is neither.
    private func fail(_ task: WKURLSchemeTask, status: Int) {
        guard let url = task.request.url,
              let response = HTTPURLResponse(
                  url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])
        else {
            task.didFailWithError(CocoaError(.fileNoSuchFile))
            return
        }
        task.didReceive(response)
        task.didFinish()
    }

    /// `files_resolve(token, rel)`: the one call that decides whether a path
    /// may be read and what its real path is.
    ///
    /// **A `Result` and not a `throw`**, so the core's refusal and a bridge
    /// that could not ask at all arrive at the caller the same way -- which is
    /// what the nine calls want, because both are answered to the page as
    /// `.failure` with the core's own sentence in it.
    private func resolve(_ rel: String) -> Result<Any, CoreFailure> {
        do {
            return .success(try askCore("files_resolve", ["token": token, "rel": rel]))
        } catch let failure as CoreFailure {
            return .failure(failure)
        } catch {
            return .failure(.refused("the core could not answer"))
        }
    }

    /// The same call, as the object the callers index into.
    ///
    /// ⚠️ **This exists because `resolve` answers a `Result` and not a thrown
    /// error.** When it was changed to a `Result`, the two call sites that want
    /// the object -- `.read`/`.readRel` and `.openPath` in `ask` -- kept writing
    /// `try resolve(…)` and then used the value as a dictionary, which is a
    /// `Result<Any, CoreFailure>` and has no subscripts. (The third call site,
    /// `.info`'s `return resolve("")`, wants the `Result` itself and was never
    /// wrong.) The full-tree app build (`xcodebuild -target Ghostty`) reported
    /// both, at `PreviewBridge.swift:220:32` and `:241:50`; the Zig-only build
    /// does not compile `macos/` at all, so it was green throughout.
    ///
    /// The one refusal that is this function's own is the shape: a core that
    /// answered with something that is not an object is not a dictionary, and
    /// reading `["path"]` out of it would be inventing one.
    private func resolvedObject(_ rel: String) -> Result<[String: Any], CoreFailure> {
        switch resolve(rel) {
        case .failure(let why):
            return .failure(why)
        case .success(let value):
            guard let object = value as? [String: Any] else {
                return .failure(.refused("the core's answer is not an object"))
            }
            return .success(object)
        }
    }

    /// **The core's answer, through the door a host uses.** `req` is the same
    /// JSON request an agent's socket would carry, so the two cannot disagree
    /// about what a ticket does; the answer is `{"refused":…}` for anything the
    /// core will not do, in the one shape the core refuses in.
    ///
    /// The token is the whole of what makes this safe: it was minted for one
    /// workdir and one scope, and `Tickets.resolve` judges every path against
    /// *that ticket* on every call.
    /// **Whether this page may ask to edit at all** (task 3493). The page
    /// cannot answer: `files_resolve` says whether the ticket is bound to an
    /// editor and which plugin key it was bound to, and this bridge compares
    /// that key with the page it actually loaded. A read-only plugin's page
    /// fails `can_edit`; a page loaded from somewhere else fails the key.
    private func mayEdit() -> Bool {
        guard let key = pluginPage?.key else { return false }
        guard case .success(let value) = resolve(""),
              let object = value as? [String: Any]
        else { return false }
        return PreviewSave.mayEdit(
            canEdit: object["can_edit"] as? Bool ?? false,
            ticketPlugin: object["edit_plugin"] as? String,
            pagePlugin: key)
    }

    /// What the core's proposal says, in the two questions the host asks:
    /// may the person be asked at all, and what does the change amount to.
    ///
    /// **Lines, not segments**, and only `mine_only`: `theirs_only` is the
    /// disk's change already, `same` is no change, and a conflict is counted
    /// apart because it is the one kind that stops the question.
    private static func saveRecord(
        _ proposal: [String: Any], name: String, baseVersion: String
    ) -> SaveRecord? {
        guard let facts = PreviewSave.Facts(proposal) else { return nil }
        var added = 0, removed = 0, changed = 0
        for segment in proposal["segments"] as? [[String: Any]] ?? [] {
            guard segment["kind"] as? String == "mine_only" else { continue }
            let base = (segment["base"] as? [Any])?.count ?? 0
            let mine = (segment["mine"] as? [Any])?.count ?? 0
            if base == 0 { added += mine }
            else if mine == 0 { removed += base }
            else { changed += max(base, mine) }
        }
        return SaveRecord(
            facts: facts,
            added: added,
            removed: removed,
            changed: changed,
            name: name,
            baseVersion: baseVersion)
    }

    /// The person's own question, drawn by the host and not by the page.
    ///
    /// **The counts are the core's**, and the sentence says Polter looks at
    /// the file once more before writing, because it does: a disk that moves
    /// now comes back `changed` and nothing is written.
    private func askPerson(_ record: SaveRecord) -> PreviewSave.Person {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "Write these changes?",
            comment: "预览编辑：宿主写入前的确认标题")
        alert.informativeText = String(
            format: String(
                localized: "%@ — %d added, %d removed, %d changed. Polter checks the file again before writing.",
                comment: "预览编辑：写盘确认的正文，%@ 是文件名，后面是新增/删除/修改的行数"),
            record.name, record.added, record.removed, record.changed)
        alert.addButton(withTitle: String(
            localized: "Write", comment: "预览编辑：写入按钮"))
        alert.addButton(withTitle: String(
            localized: "Cancel", comment: "预览编辑：取消写入按钮"))
        return alert.runModal() == .alertFirstButtonReturn ? .write : .cancel
    }

    private func askCore(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        guard let delegate = NSApp.delegate as? AppDelegate,
              let app = delegate.ghostty.app
        else { throw CoreFailure.refused("Polter's core is not running") }

        guard let body = try? JSONSerialization.data(withJSONObject: ["method": method, "params": params])
        else { throw CoreFailure.refused("that request could not be built") }
        let bytes = Array(body)

        // The persona buffer rule: ask for the size, allocate once, ask again.
        let need = bytes.withUnsafeBufferPointer { req in
            Int(ghostty_app_files(app, req.baseAddress, UInt(req.count), nil, 0))
        }
        // **Zero is this door's "that is not one of the five"**, named rather
        // than read as an empty answer: a host that asked for something else
        // should not be handed somebody else's shape.
        guard need > 0 else {
            throw CoreFailure.refused("\(method) is not a request the core answers for a host")
        }

        var buffer = [CChar](repeating: 0, count: need + 1)
        let wrote = bytes.withUnsafeBufferPointer { req in
            buffer.withUnsafeMutableBufferPointer { out in
                Int(ghostty_app_files(app, req.baseAddress, UInt(req.count), out.baseAddress, UInt(out.count)))
            }
        }
        guard wrote > 0, wrote <= need else {
            throw CoreFailure.refused("the core's answer changed size between asking and reading")
        }
        guard let text = String(bytes: buffer.prefix(wrote).map { UInt8(bitPattern: $0) }, encoding: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else {
            throw CoreFailure.refused("the core's answer is not JSON")
        }
        if parsed["refused"] != nil {
            throw CoreFailure.refused(parsed["why"] as? String ?? "refused")
        }
        return parsed
    }

    /// A span of a file the core named, clamped to what is really there.
    ///
    /// `truncated` is about the **ask**, not the file: it says whether this
    /// answer was cut at what was asked for, which is the difference between
    /// "that is all of it" and "that is all you were given".
    private func read(_ resolved: [String: Any], offset: Int, length: Int) -> Result<Any, CoreFailure> {
        guard let path = resolved["path"] as? String,
              let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        else { return .failure(.refused("the file could not be read")) }
        defer { try? handle.close() }

        try? handle.seek(toOffset: UInt64(offset))
        let data = (try? handle.read(upToCount: length)) ?? Data()
        return .success([
            "base64": data.base64EncodedString(),
            "size": resolved["size"] ?? 0,
            "truncated": data.count >= length,
        ])
    }
}

/// Why a call did not answer: the core's own words where the core refused, and
/// a sentence of this file's where the core could not be asked at all.
struct CoreFailure: Error {
    let message: String

    static func refused(_ why: String) -> CoreFailure { CoreFailure(message: why) }
}
