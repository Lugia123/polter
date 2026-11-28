// A WKWebView probe for the plugin pages (#3502, task 3498).
//
// **Why this exists.** Two negative readings on the mac candidate could not
// be settled by reading the page: a table whose header drew but whose body
// did not, and a Word document that failed with "The I/O read operation
// failed." This probe loads the real page from the repository over a custom
// scheme, with the host's CSP and (in `rules` modes) the same content rule
// list, and prints what the page actually did.
//
// It is not a gate and not part of CI: it opens a window for a few seconds
// and needs a full AppKit run loop (a hand-rolled RunLoop starves the frame
// scheduler, which is half of what is being measured). Compile and run it by
// hand:
//
//   swiftc -O -framework WebKit -framework AppKit \
//     tools/build-preview-fixes-3502/wk-preview-probe.swift -o /tmp/probe
//   /tmp/probe <pluginDir> <pluginKey> <file> [visible|covered|hidden|rules|rules-covered|rules-blob]
//
// Modes:
//   visible       the window is on screen (the control case)
//   covered       another opaque window covers it -- WebKit calls the view
//                 occluded and stops animation frames after the first one,
//                 which is how #3502's CSV reading was reproduced
//   hidden        the page's window is ordered out
//   rules         the app's content rule list: block everything, allow the
//                 two preview schemes. Blob/FileReader reads fail under it.
//   rules-covered rules + covered
//   rules-blob    rules with a `^blob:` allow -- the proposed host fix; it
//                 makes Blob reads and docx-preview's images work again
//
// `window.polter` is a mock: `info` says the file is UTF-8 text, editable and
// `can_edit: true`, `read` serves the bytes given on the command line. What
// it therefore cannot measure is the real bridge and the core -- the tester's
// job. It measures the page, the scheme, the CSP and the content rule list.
//
// The page is left alone; the one change it sometimes makes is the probe's
// own `window.__harness` counters.

import AppKit
import WebKit
import Foundation

// A minimal host that reproduces the plugin-page environment: a custom
// scheme, the plugin page's CSP, a mock window.polter, and a window that is
// actually on screen (rAF is throttled for hidden views, so an invisible
// harness would answer the wrong question).

final class Scheme: NSObject, WKURLSchemeHandler {
    let root: String
    init(root: String) { self.root = root }
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { task.didFailWithError(err("no url")); return }
        var path = url.path.isEmpty ? "/index.html" : url.path
        if path == "/" { path = "/index.html" }
        let file = root + path
        guard let data = FileManager.default.contents(atPath: file) else {
            task.didFailWithError(err("missing \(file)")); return
        }
        let ext = (file as NSString).pathExtension.lowercased()
        let type: String
        switch ext {
        case "html", "htm": type = "text/html; charset=utf-8"
        case "js", "mjs": type = "text/javascript; charset=utf-8"
        case "css": type = "text/css; charset=utf-8"
        default: type = "application/octet-stream"
        }
        let policy = [
            "default-src 'self'",
            "script-src 'self' 'unsafe-inline'",
            "style-src 'self' 'unsafe-inline'",
            "img-src 'self' data:",
            "font-src 'self' data:",
            "connect-src 'none'",
            "frame-src 'none'",
            "object-src 'none'",
            "form-action 'none'",
            "base-uri 'none'",
            "frame-ancestors 'none'",
        ].joined(separator: "; ")
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": type, "Content-Security-Policy": policy,
                           "X-Content-Type-Options": "nosniff"])!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
    func err(_ s: String) -> NSError { NSError(domain: "harness", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }
}

let args = CommandLine.arguments
guard args.count >= 4 else { print("usage: harness <pluginDir> <pluginKey> <file>"); exit(2) }
let pluginDir = args[1], pluginKey = args[2], dataFile = args[3]
let fileData = try! Data(contentsOf: URL(fileURLWithPath: dataFile))
let b64 = fileData.base64EncodedString()
let fileSize = fileData.count
let name = (dataFile as NSString).lastPathComponent

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let injection = """
window.__harness = { errors: [], logs: [], raf: 0 };
window.addEventListener('error', function (e) { window.__harness.errors.push(String(e.message)); });
window.addEventListener('unhandledrejection', function (e) { window.__harness.errors.push('rejection: ' + String(e.reason && (e.reason.message || e.reason))); });
['log','warn','error'].forEach(function (k) { var old = console[k]; console[k] = function () { try { window.__harness.logs.push(k + ': ' + Array.prototype.join.call(arguments, ' ')); } catch (e) {} old.apply(console, arguments); }; });
(function tick(){ window.__harness.raf++; requestAnimationFrame(tick); })();
try { var __b = new Blob([new Uint8Array([1,2,3,4])]); window.__blobAb = 'pending'; __b.arrayBuffer().then(function(x){ window.__blobAb='ok:'+x.byteLength; }).catch(function(e){ window.__blobAb='err:'+e.name+':'+e.message; });
  window.__blobFr='pending'; var __r=new FileReader(); __r.onload=function(){ window.__blobFr='ok:'+(__r.result.byteLength); }; __r.onerror=function(){ window.__blobFr='err:'+(__r.error && (__r.error.name+':'+__r.error.message)); }; __r.readAsArrayBuffer(__b);
} catch (e) { window.__blobAb = 'throw:'+e.message; }
window.__file = atob('\(b64)');
window.__fileBytes = (function(){ var s = window.__file, out = new Uint8Array(s.length); for (var i=0;i<s.length;i++) out[i]=s.charCodeAt(i); return out; })();
window.polter = {
  info: function () { return Promise.resolve({ name: '\(name)', kind: 'file', size: \(fileSize), mtime_ns: '1', encoding: 'utf-8', eol: 'lf', editable: true, not_editable: null, can_edit: true, version: 'v1' }); },
  read: function (offset, length) {
    var all = window.__fileBytes;
    var end = Math.min(all.length, offset + length);
    var slice = all.slice(offset, end);
    var bin = ''; for (var i=0;i<slice.length;i++) bin += String.fromCharCode(slice[i]);
    return Promise.resolve({ base64: btoa(bin), size: all.length, truncated: slice.length >= length });
  },
  look: function () { return Promise.resolve({ colours: {}, font: {}, size: {}, radius: {} }); },
  propose: function () { return Promise.resolve({ proposal_id: 'p1', disk_changed: false, conflicts: 0, whole_file: false, segments: [] }); },
  confirmSave: function () { return Promise.resolve({ status: 'written' }); },
  dirty: function () {}
};
"""

let config = WKWebViewConfiguration()
config.websiteDataStore = .nonPersistent()
config.preferences.javaScriptCanOpenWindowsAutomatically = false
config.setURLSchemeHandler(Scheme(root: pluginDir), forURLScheme: "polter-plugin-page")
config.userContentController.addUserScript(WKUserScript(source: injection, injectionTime: .atDocumentStart, forMainFrameOnly: true))

let rect = NSRect(x: 60, y: 60, width: 900, height: 700)
let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
window.level = .normal
window.isOpaque = true
let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: config)
window.contentView = web
window.orderFrontRegardless()
app.activate(ignoringOtherApps: true)

var navDone = false
final class Nav: NSObject, WKNavigationDelegate {
    var done: () -> Void = {}
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { done() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { done() }
}
let nav = Nav()
nav.done = { navDone = true }
web.navigationDelegate = nav

let url = URL(string: "polter-plugin-page://\(pluginKey)/page/index.html")!
let mode = args.count >= 5 ? args[4] : "visible"
var cover: NSWindow? = nil
if mode == "covered" {
    let c = NSWindow(contentRect: rect.insetBy(dx: -40, dy: -40), styleMask: [.borderless], backing: .buffered, defer: false)
    c.backgroundColor = .black
    c.isOpaque = true
    c.level = .normal
    c.orderFrontRegardless()
    cover = c
}
func startLoad() {
    web.load(URLRequest(url: url))
    if mode == "hidden" { window.orderOut(nil) }
}
if mode == "rules" || mode == "rules-covered" || mode == "rules-blob" {
    // The app adds a content rule list that blocks everything but the page's
    // own schemes. Compile the same one before loading.
    var rules = "[{\"trigger\": {\"url-filter\": \".*\"}, \"action\": {\"type\": \"block\"}}, {\"trigger\": {\"url-filter\": \"^polter-plugin-page://\"}, \"action\": {\"type\": \"ignore-previous-rules\"}}, {\"trigger\": {\"url-filter\": \"^polter-file://\"}, \"action\": {\"type\": \"ignore-previous-rules\"}}]"
    if mode == "rules-blob" {
        rules = "[{\"trigger\": {\"url-filter\": \".*\"}, \"action\": {\"type\": \"block\"}}, {\"trigger\": {\"url-filter\": \"^polter-plugin-page://\"}, \"action\": {\"type\": \"ignore-previous-rules\"}}, {\"trigger\": {\"url-filter\": \"^polter-file://\"}, \"action\": {\"type\": \"ignore-previous-rules\"}}, {\"trigger\": {\"url-filter\": \"^blob:\"}, \"action\": {\"type\": \"ignore-previous-rules\"}}]"
    }
    WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "harness", encodedContentRuleList: rules) { list, error in
        if let list = list { config.userContentController.add(list) }
        if let error = error { print("RULES ERROR: \(error)") }
        if mode == "rules-covered" {
            let c = NSWindow(contentRect: rect.insetBy(dx: -40, dy: -40), styleMask: [.borderless], backing: .buffered, defer: false)
            c.backgroundColor = .black; c.isOpaque = true; c.level = .normal; c.orderFrontRegardless(); cover = c
        }
        startLoad()
    }
} else {
    startLoad()
}

let probe = """
(function () {
  var grid = document.getElementById('grid');
  var body = document.getElementById('body');
  var rows = document.getElementById('rows');
  var notice = document.getElementById('notice');
  var doc = document.getElementById('document');
  return JSON.stringify({
    href: location.href,
    ready: document.readyState,
    gridHidden: grid ? grid.hidden : null,
    gridClientH: grid ? grid.clientHeight : null,
    gridScrollH: grid ? grid.scrollHeight : null,
    bodyStyleH: body ? body.style.height : null,
    rowsChildren: rows ? rows.children.length : null,
    rowCount: document.querySelectorAll('#rows .row').length,
    cellCount: document.querySelectorAll('#rows .cell').length,
    headCells: document.querySelectorAll('#head .cell').length,
    notice: notice ? notice.textContent : null,
    documentChildren: doc ? doc.children.length : null,
    imgCount: document.querySelectorAll('#document img').length,
    imgSrcs: Array.from(document.querySelectorAll('#document img')).slice(0,3).map(function(i){ return (i.getAttribute('src')||'').slice(0,30) + '|' + i.naturalWidth; }),
    docNotice: doc ? doc.textContent.slice(0, 200) : null,
    raf: window.__harness ? window.__harness.raf : null,
    errors: window.__harness ? window.__harness.errors : null,
    logs: window.__harness ? window.__harness.logs.slice(0, 20) : null,
    hasRAF: typeof requestAnimationFrame,
    hasBlobArrayBuffer: typeof Blob.prototype.arrayBuffer,
    hasFileReader: typeof FileReader,
    hasDocx: typeof docx,
    hasJSZip: typeof JSZip,
    blobAb: window.__blobAb || null,
    blobFr: window.__blobFr || null
  }, null, 1);
})()
"""
func runProbe() {
    web.evaluateJavaScript(probe) { result, error in
        if let error = error { print("EVAL ERROR: \(error)") }
        print(result as? String ?? "nil")
        window.close()
        app.terminate(nil)
        exit(0)
    }
}
// A real application run loop, not a hand-rolled one: the display link that
// drives requestAnimationFrame is part of NSApplication's run, and a harness
// that pumps RunLoop itself can starve it (which would look exactly like the
// bug we are investigating).
DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { runProbe() }
app.run()
