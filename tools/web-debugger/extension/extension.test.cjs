"use strict";

const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { test } = require("node:test");
const vm = require("node:vm");

const PAGE = "http://127.0.0.1:18765/";
const SAVE = PAGE + "save";
const TAB = 7;
const FRAME = { frameId: "main", loaderId: "document" };
const manifest = JSON.parse(readFileSync(join(__dirname, "manifest.json"), "utf8"));
const popupURL = "chrome-extension://offline-test/popup.html";
const source = readFileSync(join(__dirname, "worker.js"), "utf8");
const popupSource = readFileSync(join(__dirname, "popup.js"), "utf8");

function signal() {
  const listeners = [];
  return {
    addListener(listener) { listeners.push(listener); },
    emit(...args) { return Promise.all(listeners.map((listener) => listener(...args))); },
  };
}

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

const turn = () => new Promise((resolve) => setImmediate(resolve));
const clone = (item) => JSON.parse(JSON.stringify(item));

function workerSource() {
  const floors = {
    scope: ["tab.url === PAGE", "Boolean(tab.url)"],
    resume: ['command(s, "Debugger.resume").then', 'Promise.resolve().then'],
    single: ["if (s.saveRequest !== undefined) {", "if (false) {"],
    cleanup: ["s.requestId = undefined;", "s.requestId = s.requestId;"],
    wire: ["v: 1, type: \"report\", requestId, errors, dom, breakpoint: s.breakpoint,",
      "v: 1, type: \"report\", requestId, errors, dom, breakpoint: s.breakpoint, screenshot: \"leak\","],
  };
  const mutation = process.env.P0_BREAK;
  if (!mutation) return source;
  const [needle, replacement] = floors[mutation];
  assert(source.includes(needle), "floor must replace an existing expression");
  return source.replace(needle, replacement);
}

function harness(options = {}) {
  const tab = { id: TAB, incognito: false, active: true, url: PAGE, ...options.tab };
  const calls = [];
  const messages = [];
  const methods = {
    "Page.getFrameTree": () => ({ frameTree: { frame: {
      id: FRAME.frameId, loaderId: FRAME.loaderId, url: PAGE, ...options.frame,
    } } }),
    "DOM.getDocument": () => ({ root: { nodeId: 4, documentURL: PAGE } }),
    "DOM.querySelectorAll": () => ({ nodeIds: [9] }),
    "Page.captureScreenshot": () => ({ data: "cG5n" }),
    ...options.methods,
  };
  const chrome = {
    tabs: {
      get: async () => ({ ...tab }), onUpdated: signal(), onRemoved: signal(),
    },
    debugger: {
      onEvent: signal(), onDetach: signal(),
      attach: async (...args) => {
        calls.push(["attach", ...args]);
        return options.attach?.();
      },
      detach: async (...args) => { calls.push(["detach", ...args]); },
      sendCommand: async (_target, name, params) => {
        calls.push([name, params]);
        return methods[name]?.();
      },
    },
    runtime: {
      id: "offline-test", getURL: () => popupURL, onConnect: signal(),
      sendNativeMessage: async (host, report) => {
        calls.push(["native", host, clone(report)]);
        return options.ack ? options.ack(report) : { v: 1, ok: true, requestId: report.requestId };
      },
    },
  };
  vm.runInNewContext(workerSource(), { chrome }, { filename: "worker.js" });
  const port = {
    name: "p0-popup",
    sender: { id: chrome.runtime.id, url: popupURL, ...options.sender },
    onMessage: signal(), onDisconnect: signal(),
    postMessage(message) { messages.push(clone(message)); },
  };
  let id = 0;
  return {
    chrome, tab, calls, messages,
    event: (method, params, tabId = TAB) => chrome.debugger.onEvent.emit({ tabId }, method, params),
    state: () => messages.findLast((message) => message.state)?.state,
    result: () => messages.findLast((message) => message.id !== undefined),
    connect: async () => {
      await chrome.runtime.onConnect.emit(port);
      await port.onMessage.emit({ action: "bind", tabId: TAB });
    },
    act: (action) => port.onMessage.emit({ action, id: ++id }),
  };
}

async function request(h, changes = {}) {
  await h.event("Network.requestWillBeSent", {
    requestId: "cdp-1", ...FRAME, type: "Fetch",
    request: { method: "GET", url: SAVE }, ...changes,
  });
}

async function response(h, changes = {}, responseChanges = {}) {
  await h.event("Network.responseReceived", {
    requestId: "cdp-1", ...FRAME,
    response: { status: 422, url: SAVE, headers: { "x-ReQuEsT-iD": "p0-51" }, ...responseChanges },
    ...changes,
  });
}

async function fixtureContext(h) {
  await h.event("Runtime.executionContextCreated", {
    context: { id: 10, auxData: { frameId: FRAME.frameId, isDefault: true } },
  });
  await h.event("Debugger.scriptParsed", { scriptId: "script", executionContextId: 10, url: PAGE });
}

const paused = {
  reason: "other", callFrames: [{ location: { scriptId: "script" }, functionName: "private" }],
};
const consoleError = {
  type: "error", timestamp: Date.now() + 60_000, executionContextId: 10,
  args: [{ type: "string", value: "simulated text that must stay out of the report" }],
};

test("manifest uses MV3, only action permissions, and blocks incognito", () => {
  assert.equal(manifest.manifest_version, 3);
  assert.equal(manifest.incognito, "not_allowed");
  assert.deepEqual(manifest.permissions, ["activeTab", "debugger", "nativeMessaging"]);
  assert.equal(manifest.host_permissions, undefined);
  assert.equal(manifest.content_scripts, undefined);
  assert.equal(manifest.externally_connectable, undefined);
});

test("explicit grant rejects outside scope, pending navigation and incognito", async () => {
  const invalidTabs = [
    { url: "https://example.test/" },
    { url: "http://localhost:18765/" },
    { url: "http://127.0.0.1:18765/?x=1" },
    { url: PAGE + "#hash" },
    { url: SAVE },
    { url: undefined },
    { pendingUrl: "https://example.test/" },
    { incognito: true },
    { active: false },
  ];
  for (const tab of invalidTabs) {
    const h = harness({ tab });
    await h.connect();
    await h.act("grant");
    assert.equal(h.calls.length, 0, JSON.stringify(tab));
    assert.match(h.result().error, /实验首页/);
  }
  const h = harness();
  await h.connect();
  await h.act("report");
  assert.equal(h.calls.length, 0);
});

test("popup sender and top-level CDP document are both checked", async () => {
  const other = harness({ sender: { url: PAGE } });
  await other.connect();
  await other.act("grant");
  assert.equal(other.messages.length, 0);
  assert.equal(other.calls.length, 0);
  const h = harness({ frame: { url: "https://example.test/" } });
  await h.connect();
  await h.act("grant");
  assert.equal(h.state().phase, "idle");
  assert(h.calls.some(([name]) => name === "detach"));
  assert(!h.calls.some(([name]) => name === "Runtime.enable"));
});

test("valid fixture emits only the exact native protocol; screenshot stays in popup", async () => {
  const h = harness();
  await h.connect();
  assert.equal(h.calls.length, 0);
  await h.act("grant");
  await fixtureContext(h);
  await request(h);
  await response(h);
  await h.event("Runtime.consoleAPICalled", consoleError);
  await h.event("Debugger.paused", paused);
  await turn();
  await h.act("screenshot");
  assert.equal(h.result().screenshot, "cG5n");
  await h.act("dom");
  assert.deepEqual(h.result().dom, { buttons: 1 });
  await h.act("report");
  assert.deepEqual(h.calls.filter(([name]) => name === "native"), [
    ["native", "com.polter.web_debugger_p0", {
      v: 1, type: "report", requestId: "p0-51",
      errors: [{ code: "HTTP_422" }, { code: "JS_ERROR" }],
      dom: { buttons: 1 }, breakpoint: true,
    }],
  ]);
  assert.equal(h.result().ack, "p0-51");
  await h.act("report");
  assert.match(h.result().error, /已发送过报告/);
  assert.equal(h.calls.filter(([name]) => name === "native").length, 1);
});

test("network accepts only a direct fixture GET 422 with one valid header", async () => {
  const cases = [
    { start: null },
    { start: { frameId: "iframe" } },
    { start: { loaderId: "old" } },
    { start: { request: { method: "POST", url: SAVE } } },
    { start: { request: { method: "GET", url: SAVE + "?x=y" } } },
    { start: { request: { method: "GET", url: "http://localhost:18765/save" } } },
    { start: { redirectResponse: {} } },
    { end: { frameId: "iframe" } },
    { end: { requestId: "unobserved" } },
    { result: { url: SAVE + "?x=y" } },
    { result: { status: 200 } },
    { result: { fromServiceWorker: true } },
    { result: { headers: {} } },
    { result: { headers: { "X-Request-Id": "p0-1", "x-request-id": "p0-2" } } },
    ...["p0-", "p0-1234567890123", "p0-1\n", "p0-1, p0-2", "p0-１", 1].map((id) => ({
      result: { headers: { "X-Request-Id": id } },
    })),
  ];
  for (const { start, end, result } of cases) {
    const h = harness();
    await h.connect();
    await h.act("grant");
    if (start !== null) await request(h, start);
    await response(h, end, result);
    await h.act("report");
    assert(!h.calls.some(([name]) => name === "native"), JSON.stringify({ start, end, result }));
    assert.equal(h.state().requestId, undefined);
  }
});

test("pause resumes immediately and only a fixture hit becomes evidence after resume", async () => {
  const resume = deferred();
  const h = harness({ methods: { "Debugger.resume": () => resume.promise } });
  await h.connect();
  await h.act("grant");
  await fixtureContext(h);
  await request(h);
  await response(h);
  const hit = h.event("Debugger.paused", paused);
  assert.equal(h.calls.at(-1)[0], "Debugger.resume");
  assert.equal(h.state().breakpoint, false);
  resume.resolve();
  await hit;
  await turn();
  assert.equal(h.state().breakpoint, true);
});

test("previous console and pause events, child-frame events and stale console timestamps stay out", async () => {
  const h = harness();
  await h.connect();
  await h.act("grant");
  await fixtureContext(h);
  await h.event("Runtime.consoleAPICalled", consoleError);
  await h.event("Debugger.paused", paused);
  await turn();
  await request(h);
  await response(h);
  await h.event("Runtime.consoleAPICalled", { ...consoleError, timestamp: 0 });
  await h.event("Runtime.consoleAPICalled", { ...consoleError, executionContextId: 11 });
  await h.event("Debugger.paused", {
    ...paused, callFrames: [{ location: { scriptId: "iframe" } }],
  });
  await turn();
  await h.act("report");
  const sent = h.calls.find(([name]) => name === "native")[2];
  assert.deepEqual(sent.errors, [{ code: "HTTP_422" }]);
  assert.equal(sent.breakpoint, false);
});

test("second save revokes even if the first request has not finished", async () => {
  const h = harness();
  await h.connect();
  await h.act("grant");
  await request(h);
  await request(h, { requestId: "cdp-2" });
  await turn();
  assert.equal(h.state().phase, "idle");
  assert.match(h.state().notice, /第二次保存/);
  await response(h);
  await h.act("report");
  assert(!h.calls.some(([name]) => name === "native"));
});

test("second save wipes the first result and cancels a report awaiting DOM", async () => {
  const nodes = deferred();
  const h = harness({ methods: { "DOM.querySelectorAll": () => nodes.promise } });
  await h.connect();
  await h.act("grant");
  await fixtureContext(h);
  await request(h);
  await response(h);
  await h.event("Runtime.consoleAPICalled", consoleError);
  await h.event("Debugger.paused", paused);
  await turn();
  assert.equal(h.state().requestId, "p0-51");
  assert.equal(h.state().jsError, true);
  assert.equal(h.state().breakpoint, true);
  const reporting = h.act("report");
  await turn();
  assert.equal(h.calls.at(-1)[0], "DOM.querySelectorAll");
  await request(h, { requestId: "cdp-2" });
  const stopped = h.messages.findLast((message) => message.state?.phase === "stopping").state;
  assert.equal(stopped.requestId, undefined);
  assert.equal(stopped.jsError, false);
  assert.equal(stopped.breakpoint, false);
  nodes.resolve({ nodeIds: [9] });
  await reporting;
  assert(!h.calls.some(([name]) => name === "native"));
  await h.act("grant");
  assert.equal(h.state().phase, "ready");
  assert.equal(h.state().requestId, undefined);
});

test("F12 detach wipes state, drops late native ACK and requires a fresh explicit grant", async () => {
  const ack = deferred();
  const h = harness({ ack: () => ack.promise });
  await h.connect();
  await h.act("grant");
  await request(h);
  await response(h);
  const report = h.act("report");
  await turn();
  assert.equal(h.calls.at(-1)[0], "native");
  await h.chrome.debugger.onDetach.emit({ tabId: TAB }, "canceled_by_user");
  await turn();
  assert.equal(h.state().phase, "idle");
  assert.equal(h.state().requestId, undefined);
  ack.resolve({ v: 1, ok: true, requestId: "p0-51" });
  await report;
  assert(!h.messages.some((message) => message.ack));
  assert(!h.calls.some(([name]) => name === "detach"));
  assert.equal(h.calls.filter(([name]) => name === "attach").length, 1);
});

test("manual revocation and navigation both drop a screenshot already in flight", async () => {
  for (const cancel of [
    (h) => h.act("revoke"),
    (h) => h.chrome.tabs.onUpdated.emit(TAB, { status: "loading" }),
    (h) => h.event("Page.navigatedWithinDocument", { frameId: FRAME.frameId, url: PAGE + "#x" }),
  ]) {
    const capture = deferred();
    const h = harness({ methods: { "Page.captureScreenshot": () => capture.promise } });
    await h.connect();
    await h.act("grant");
    const capturing = h.act("screenshot");
    await turn();
    assert.equal(h.calls.at(-1)[0], "Page.captureScreenshot");
    await cancel(h);
    capture.resolve({ data: "late" });
    await capturing;
    assert.equal(h.state().phase, "idle");
    assert(!h.messages.some((message) => message.screenshot));
    assert.equal(h.calls.at(-1)[0], "detach");
  }
});

test("revoking an attachment in flight detaches it without enabling domains", async () => {
  const attaching = deferred();
  const h = harness({ attach: () => attaching.promise });
  await h.connect();
  const granting = h.act("grant");
  await turn();
  assert.equal(h.state().phase, "starting");
  const revoking = h.act("revoke");
  assert.equal(h.state().phase, "stopping");
  attaching.resolve();
  await Promise.all([granting, revoking]);
  assert.deepEqual(h.calls.map(([name]) => name), ["attach", "detach"]);
  assert.equal(h.state().phase, "idle");
});

test("a mismatched native ACK is rejected", async () => {
  const h = harness({ ack: () => ({ v: 1, ok: true, requestId: "p0-52" }) });
  await h.connect();
  await h.act("grant");
  await request(h);
  await response(h);
  await h.act("report");
  assert.match(h.result().error, /确认不匹配/);
});

async function openPopup(tab) {
  const elements = new Map();
  const outgoing = [];
  const port = {
    onMessage: signal(), onDisconnect: signal(),
    postMessage(message) { outgoing.push(clone(message)); },
  };
  const windowEvents = signal();
  const document = {
    getElementById(id) {
      const events = signal();
      const element = {
        events, addEventListener: (_name, handler) => events.addListener(handler),
        removeAttribute(name) { delete this[name]; },
      };
      elements.set(id, element);
      return element;
    },
  };
  const chrome = {
    runtime: { connect: () => port },
    tabs: { query: async () => [{ id: TAB, incognito: false, ...tab }] },
  };
  vm.runInNewContext(popupSource, {
    chrome, document, window: { addEventListener: (_name, handler) => windowEvents.addListener(handler) },
  }, { filename: "popup.js" });
  await turn();
  assert.deepEqual(outgoing, [{ action: "bind", tabId: TAB }]);
  await port.onMessage.emit({ state: { phase: "idle" } });
  return { elements, outgoing, port };
}

test("popup distinguishes an unreadable tab URL from a known disallowed URL", async () => {
  const unreadable = await openPopup({});
  assert.match(unreadable.elements.get("status").textContent, /工具栏手动点击扩展图标.*activeTab/);
  const disallowed = await openPopup({ url: PAGE + "?outside=1" });
  assert.equal(disallowed.elements.get("status").textContent, "请打开普通窗口中的实验首页。");
  for (const { elements, outgoing } of [unreadable, disallowed]) {
    assert.equal(elements.get("grant").disabled, true);
    await elements.get("grant").events.emit();
    assert.deepEqual(outgoing, [{ action: "bind", tabId: TAB }]);
  }
});

test("popup previews only its own requested screenshot and clears it when stopped", async () => {
  const { elements, outgoing, port } = await openPopup({ url: PAGE });
  await elements.get("grant").events.emit();
  assert.equal(outgoing.at(-1).action, "grant");
  await port.onMessage.emit({ state: { phase: "ready" } });
  await port.onMessage.emit({ id: outgoing.at(-1).id });
  await elements.get("screenshot").events.emit();
  const screenshotId = outgoing.at(-1).id;
  await port.onMessage.emit({ id: screenshotId - 1, screenshot: "old" });
  assert.equal(elements.get("preview").src, undefined);
  await port.onMessage.emit({ id: screenshotId, screenshot: "png" });
  assert.equal(elements.get("preview").src, "data:image/png;base64,png");
  await port.onMessage.emit({ state: { phase: "idle" } });
  assert.equal(elements.get("preview").src, undefined);
  assert.equal(elements.get("preview").hidden, true);
});
