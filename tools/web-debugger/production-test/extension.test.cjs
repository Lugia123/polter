const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const extension = join(__dirname, "../../../plugins/web-debugger/chrome-extension");
const read = (name) => readFileSync(join(extension, name), "utf8");
const url = "https://example.test/private?session=secret";
const popupUrl = "chrome-extension://mock/popup.html";

function events() {
  const listeners = [];
  return {
    addListener: (listener) => listeners.push(listener),
    emit: (...args) => listeners.forEach((listener) => listener(...args)),
  };
}

function ports(name, sender) {
  const endpoint = (sender) => ({ name, sender, onMessage: events(), onDisconnect: events() });
  const client = endpoint();
  const server = endpoint(sender);
  let connected = true;
  function wire(local, remote) {
    local.postMessage = (value) => {
      assert.ok(connected);
      remote.onMessage.emit(structuredClone(value));
    };
    local.disconnect = () => {
      if (!connected) return;
      connected = false;
      remote.onDisconnect.emit();
    };
  }
  wire(client, server);
  wire(server, client);
  return [client, server];
}

class PageError extends Event {
  get isTrusted() {
    return true;
  }
  get message() {
    assert.fail("The collector must not read the error message");
  }
}

class PageCount extends Event {
  constructor(type, { detail }) {
    super(type);
    this.detail = detail;
  }
}

function setup({
  deferHandshake = false, senderDocument = "current-document", collectorStarts = true,
  revalidatedDocument = "current-document", cdp,
} = {}) {
  const tab = { id: 7, active: true, url };
  const window = new EventTarget();
  const onConnect = events();
  const onMessage = events();
  const onUpdated = events();
  const onRemoved = events();
  let monotonicNow = 0;
  let wallNow = 100_000;
  const calls = [];
  const reports = [];
  const nativeCalls = [];
  const nativeFrames = [];
  let nativePort;
  let hostPort;
  const timers = new Map();
  let nextTimer = 0;
  let nextToken = 0;
  const clock = {
    setTimeout(callback, delay) {
      timers.set(++nextTimer, { callback, delay });
      return nextTimer;
    },
    clearTimeout(id) {
      timers.delete(id);
    },
  };
  function fireTimers(delay) {
    for (const [id, timer] of timers) {
      if (timer.delay !== delay) continue;
      timers.delete(id);
      timer.callback();
    }
  }
  let pagePort;
  let relayPort;
  const page = vm.createContext({
    ...clock,
    window, location: { href: url }, Event, ErrorEvent: PageError, CustomEvent: PageCount,
    chrome: {
      runtime: {
        connect({ name }) {
          const [client, server] = ports(name, { tab, frameId: 0, documentId: senderDocument });
          pagePort = client;
          relayPort = server;
          if (!deferHandshake) onConnect.emit(server);
          return client;
        },
      },
    },
  });
  const worker = vm.createContext({
    TextEncoder,
    atob, btoa, Blob,
    OffscreenCanvas: class {
      getContext() { return { drawImage() {}, fillRect() {} }; }
      async convertToBlob() { return new Blob(["local-preview"]); }
    },
    createImageBitmap: async () => ({ width: 200, height: 100, close() {} }),
    importScripts: (...names) => names.forEach((name) => vm.runInContext(read(name), worker)),
    ...clock,
    performance: { now: () => monotonicNow },
    Date: { now: () => wallNow },
    URL, crypto: {
      randomUUID: () => !cdp || ++nextToken === 1 ? "test-token" : `debug-token-${nextToken}`,
    },
    chrome: {
      runtime: {
        id: "mock", onConnect, onMessage,
        getURL: (path) => path === "/" ? "chrome-extension://mock/" : popupUrl,
        connectNative(name) {
          nativeCalls.push(name);
          [nativePort, hostPort] = ports(name);
          hostPort.onMessage.addListener((frame) => nativeFrames.push(frame));
          return nativePort;
        },
      },
      permissions: { onRemoved },
      ...(cdp && {
        debugger: {
          onEvent: events(), onDetach: events(), async attach() {}, async detach() {},
          async sendCommand(target, method, params) {
            assert.deepEqual(structuredClone(target), { tabId: tab.id });
            if (method === "Page.getFrameTree") return { frameTree: { frame: { id: "top", loaderId: "a", url } } };
            if (method === "Page.enable") return {};
            return cdp(method, params);
          },
        },
      }),
      tabs: { get: async (id) => id === tab.id && tab, onUpdated, onRemoved: events(), onReplaced: events() },
      scripting: {
        async executeScript({ target, world, func, args }) {
          calls.push(structuredClone({ target, world }));
          assert.equal(target.tabId, tab.id);
          if (cdp && target.documentIds && world === undefined) {
            assert.deepEqual(structuredClone(args), [url]);
            return [{ frameId: 0, documentId: revalidatedDocument, result: tab.url === url }];
          }
          if (!args) return [{ frameId: 0, documentId: revalidatedDocument, result: func() }];
          if (world === "MAIN") {
            assert.deepEqual(structuredClone(args), ["test-token"]);
            if (!collectorStarts) return [{ documentId: "current-document", result: false }];
          }
          const invoke = vm.runInContext(`(${func})`, page);
          return [{ documentId: "current-document", result: invoke(...args) }];
        },
      },
    },
  });
  vm.runInContext(read("worker.js"), worker);
  const [popup, server] = ports("popup", { url: popupUrl });
  onConnect.emit(server);
  popup.onMessage.addListener((report) => reports.push(report));
  popup.postMessage({ action: "view", tabId: tab.id });

  return {
    tab, window, reports, calls, fireTimers, nativeCalls, nativeFrames,
    elapse: (ms) => {
      monotonicNow += ms;
      wallNow += ms;
    },
    rewindWallClock: (ms) => { wallNow -= ms; },
    removePermission: () => onRemoved.emit({ permissions: ["nativeMessaging"] }),
    share: (documentId = "current-document") => popup.postMessage({ action: "share", documentId }),
    stopSharing: () => popup.postMessage({ action: "stop-sharing" }),
    reply: (ok) => nativePort.onMessage.emit({ ok }),
    hostFrame: (frame) => hostPort.postMessage(frame),
    disconnectHost: () => hostPort.disconnect(),
    async completeHandshake() {
      onConnect.emit(relayPort);
      await new Promise(setImmediate);
    },
    async start(expectedUrl = url) {
      popup.postMessage({ action: "start", expectedUrl });
      await new Promise(setImmediate);
    },
    async startDebug() {
      popup.postMessage({ action: "debug-start", documentId: "current-document" });
      await new Promise(setImmediate);
    },
    attach: (scope, grant) => popup.postMessage({ action: "debug-attach", documentId: "current-document", scope, grant }),
    popupMessage: (message) => new Promise((resolve) => {
      onMessage.emit(structuredClone(message), { url: popupUrl, id: "mock" }, (value) => resolve(structuredClone(value)));
    }),
    stop: () => popup.postMessage({ action: "stop" }),
    navigate: () => onUpdated.emit(tab.id, { status: "loading" }),
    disconnect: () => {
      pagePort.disconnect();
      pagePort.onDisconnect.emit();
    },
  };
}

test("manifest restricts permissions and wires the production entry points", () => {
  const manifest = JSON.parse(read("manifest.json"));
  assert.equal(manifest.name, "Polter Web Debugger");
  assert.equal(manifest.version, "0.2.1");
  assert.deepEqual(manifest.permissions, ["activeTab", "scripting", "debugger"]);
  assert.deepEqual(manifest.optional_permissions, ["nativeMessaging"]);
  assert.equal(manifest.host_permissions, undefined);
  assert.equal(manifest.optional_host_permissions, undefined);
  assert.equal(manifest.content_scripts, undefined);
  assert.equal(manifest.action.default_popup, "popup.html");
  assert.equal(manifest.background.service_worker, "worker.js");
});

test("manual start collects only error counts, then stop removes the collector", async () => {
  const app = setup();
  assert.deepEqual(app.calls, []);
  await app.start();
  assert.deepEqual(app.calls, [
    { target: { tabId: 7 }, world: undefined },
    { target: { tabId: 7, documentIds: ["current-document"] }, world: "MAIN" },
  ]);
  assert.deepEqual(app.reports.at(-1), {
    phase: "running", count: 0, documentId: "current-document", sharing: "idle",
  });

  app.window.dispatchEvent(new Event("error"));
  app.fireTimers(250);
  assert.equal(app.reports.at(-1).count, 0);
  app.window.dispatchEvent(new PageError("error"));
  app.window.dispatchEvent(new PageError("unhandledrejection"));
  assert.equal(app.reports.at(-1).count, 0);
  app.fireTimers(250);
  assert.equal(app.reports.at(-1).count, 2);

  app.stop();
  assert.deepEqual(app.reports.at(-1), { phase: "stopped", count: 0 });
  const observed = [];
  app.window.addEventListener("test-token:count", (event) => observed.push(event.detail));
  app.window.dispatchEvent(new PageError("error"));
  assert.deepEqual(observed, []);
});

test("non-web, background, and changed pages cannot start", async () => {
  for (const changes of [{ url: "chrome://settings" }, { active: false }, { url: url + "#next" }]) {
    const app = setup();
    Object.assign(app.tab, changes);
    await app.start();
    assert.deepEqual(app.calls, []);
    assert.equal(app.reports.at(-1).phase, changes.url?.endsWith("#next") ? "ended" : "unavailable");
  }
});

test("navigation, pagehide, and a lost connection end the check", async () => {
  const endings = [
    (app) => app.navigate(),
    (app) => app.window.dispatchEvent(new Event("pagehide")),
    (app) => app.disconnect(),
  ];
  for (const end of endings) {
    const app = setup();
    await app.start();
    app.window.dispatchEvent(new PageError("error"));
    end(app);
    assert.deepEqual(app.reports.at(-1), { phase: "ended", count: 0 });
    const reportsBeforeError = app.reports.length;
    const observed = [];
    app.window.addEventListener("test-token:count", (event) => observed.push(event.detail));
    app.window.dispatchEvent(new PageError("error"));
    app.fireTimers(250);
    assert.equal(app.reports.length, reportsBeforeError);
    assert.deepEqual(observed, []);
  }
});

test("startup waits for matching relay and collector readiness, then expires without a relay", async () => {
  const delayed = setup({ deferHandshake: true });
  await delayed.start();
  assert.equal(delayed.reports.at(-1).phase, "starting");
  assert.equal(delayed.calls.length, 1);
  await delayed.completeHandshake();
  assert.equal(delayed.reports.at(-1).phase, "running");

  const missing = setup({ deferHandshake: true });
  await missing.start();
  missing.fireTimers(5_000);
  await missing.completeHandshake();
  assert.equal(missing.reports.at(-1).phase, "failed");
  assert.equal(missing.calls.length, 1);

  const mismatched = setup({ senderDocument: "another-document" });
  await mismatched.start();
  assert.equal(mismatched.reports.at(-1).phase, "ended");
  assert.equal(mismatched.calls.length, 1);

  const rejected = setup({ collectorStarts: false });
  await rejected.start();
  assert.equal(rejected.reports.at(-1).phase, "ended");
  assert.equal(rejected.calls.length, 2);

  const interrupted = setup({ deferHandshake: true });
  await interrupted.start();
  interrupted.navigate();
  await interrupted.completeHandshake();
  assert.equal(interrupted.reports.at(-1).phase, "ended");
  assert.equal(interrupted.calls.length, 1);
});

test("explicit sharing waits for approval and only sends cumulative counts since sharing", async () => {
  const app = setup();
  app.share();
  await app.start();
  app.share("replaced-document");
  app.window.dispatchEvent(new PageError("error"));
  app.fireTimers(250);
  assert.deepEqual(app.nativeCalls, []);

  app.share();
  assert.deepEqual(app.nativeCalls, ["com.polter.web_debugger"]);
  assert.deepEqual(app.nativeFrames, [{ type: "share", document: "current-document" }]);
  assert.equal(app.reports.at(-1).sharing, "pending");
  assert.equal(app.reports.at(-1).count, 1);

  app.window.dispatchEvent(new PageError("unhandledrejection"));
  assert.equal(app.nativeFrames.length, 1);
  app.reply(true);
  assert.equal(app.reports.at(-1).sharing, "pending");
  await new Promise(setImmediate);
  assert.equal(app.reports.at(-1).sharing, "active");
  assert.equal(app.reports.at(-1).count, 2);
  assert.deepEqual(app.nativeFrames.at(-1), { type: "publish", sequence: 1, count: 0 });

  app.window.dispatchEvent(new PageError("error"));
  app.fireTimers(250);
  assert.equal(app.nativeFrames.length, 2);
  app.reply(true);
  assert.deepEqual(app.nativeFrames.at(-1), { type: "publish", sequence: 2, count: 1 });
  assert.equal(app.reports.at(-1).count, 3);
  app.stopSharing();
  assert.deepEqual(app.nativeFrames.at(-1), { type: "stop" });
  assert.equal(app.reports.at(-1).sharing, "stopped");
  app.window.dispatchEvent(new PageError("error"));
  app.fireTimers(250);
  assert.equal(app.reports.at(-1).count, 4);
  assert.equal(app.nativeFrames.length, 4);
});

test("denial, timeout, or a lost host leave local checking available", async () => {
  for (const [end, sendsStop] of [
    [(app) => app.reply(false), false],
    [(app) => app.fireTimers(30_000), true],
    [(app) => {
      app.elapse(30_000);
      app.rewindWallClock(60_000);
      app.reply(true);
    }, true],
    [(app) => app.disconnectHost(), false],
    [(app) => app.removePermission(), true],
  ]) {
    const app = setup();
    await app.start();
    app.share();
    end(app);
    app.reply(true);
    app.window.dispatchEvent(new PageError("error"));
    app.fireTimers(250);
    assert.deepEqual(app.nativeFrames, [
      { type: "share", document: "current-document" },
      ...(sendsStop ? [{ type: "stop" }] : []),
    ]);
    assert.equal(app.reports.at(-1).phase, "running");
    assert.equal(app.reports.at(-1).sharing, "unavailable");
    assert.equal(app.reports.at(-1).count, 1);
  }
});

test("navigation closes pending and active shares and ignores late replies", async () => {
  for (const approved of [false, true]) {
    const app = setup();
    await app.start();
    app.share();
    if (approved) {
      app.reply(true);
      await new Promise(setImmediate);
      assert.deepEqual(app.nativeFrames.at(-1), { type: "publish", sequence: 1, count: 0 });
    }
    app.navigate();
    app.reply(true);
    assert.deepEqual(app.nativeFrames.at(-1), { type: "stop" });
    assert.equal(app.nativeFrames.length, approved ? 3 : 2);
    assert.equal(app.reports.at(-1).phase, "ended");
  }
});

test("approval from a replaced document never starts publication", async () => {
  const app = setup({ revalidatedDocument: "another-document" });
  await app.start();
  app.share();
  app.reply(true);
  await new Promise(setImmediate);
  assert.deepEqual(app.nativeFrames, [
    { type: "share", document: "current-document" },
    { type: "stop" },
  ]);
  assert.equal(app.reports.at(-1).sharing, "unavailable");
});

test("late replies, expiry and permission removal close the host while preserving local checks", async () => {
  for (const end of [
    (app) => {
      app.window.dispatchEvent(new PageError("error"));
      app.fireTimers(250);
      app.elapse(5_000);
      app.rewindWallClock(10_000);
      app.reply(true);
    },
    (app) => app.fireTimers(5_000),
    (app) => { app.reply(true); app.elapse(60_000); app.window.dispatchEvent(new PageError("error")); app.fireTimers(250); },
    (app) => { app.reply(true); app.fireTimers(60_000); },
    (app) => app.removePermission(),
  ]) {
    const app = setup();
    await app.start();
    app.share();
    app.reply(true);
    await new Promise(setImmediate);
    end(app);
    assert.deepEqual(app.nativeFrames, [
      { type: "share", document: "current-document" },
      { type: "publish", sequence: 1, count: 0 },
      { type: "stop" },
    ]);
    const count = app.reports.at(-1).count;
    app.window.dispatchEvent(new PageError("error"));
    app.fireTimers(250);
    assert.equal(app.reports.at(-1).count, count + 1);
    assert.equal(app.reports.at(-1).sharing, "unavailable");
  }
});

test("worker requires explicit selection before approving native input and sends no text back", async () => {
  const control = { tag: "input", type: "text", rect: [10, 15, 40, 20], viewport: [200, 100] };
  const text = "private-input-never-returned";
  const executed = [];
  let app;
  app = setup({
    cdp(method, params) {
      switch (method) {
        case "DOM.getDocument": return { root: { nodeId: 1, nodeType: 9 } };
        case "DOM.querySelector": return { nodeId: 2 };
        case "Page.createIsolatedWorld": return { executionContextId: 8 };
        case "DOM.resolveNode":
          assert.deepEqual(structuredClone(params), { nodeId: 2, executionContextId: 8 });
          return { object: { objectId: "bound-control" } };
        case "Runtime.releaseObject": return {};
        case "Runtime.callFunctionOn": {
          assert.equal(params.objectId, "bound-control");
          const [phase, action, selector, , value] = params.arguments.map((argument) => argument.value);
          assert.equal(action, "input");
          assert.equal(selector, "input");
          if (phase === "prepare" || phase === "cancel") {
            assert.equal(value, undefined);
            return { result: { value: phase === "prepare" ? control : null } };
          }
          assert.equal(phase, "execute");
          assert.deepEqual(app.nativeFrames.at(-1), { type: "attach_approved", id: 2, document: "current-document" });
          executed.push(value);
          return { result: { value: true } };
        }
        default: assert.fail(`Unexpected CDP method: ${method}`);
      }
    },
  });
  await app.start();
  await app.startDebug();
  const { phase, grant } = app.reports.at(-1);
  assert.equal(phase, "active");
  assert.deepEqual(app.nativeFrames, []);
  app.attach("interact", grant);
  assert.deepEqual(app.nativeFrames, [{ type: "attach_open", document: "current-document", scope: "interact" }]);
  app.hostFrame({ type: "attach_ready", ok: true });

  const args = { selector: "input", text };
  const request = { type: "attach_run", action: "input", args, document: "current-document" };
  const base = { type: "debug-confirm", documentId: "current-document", tabId: 7, grant };
  app.hostFrame({ ...request, id: 1 });
  await new Promise(setImmediate);
  const offered = app.reports.at(-1).confirmation;
  assert.deepEqual(offered.control, { ...control, selector: "input" });
  assert.deepEqual(executed, []);
  assert.deepEqual(await app.popupMessage({ ...base, id: offered.id, approved: true }), { ok: false });
  await new Promise(setImmediate);
  assert.deepEqual(app.nativeFrames.at(-1), {
    type: "attach_result", id: 1, document: "current-document", ok: false,
  });
  assert.deepEqual(executed, []);

  app.hostFrame({ ...request, id: 2 });
  await new Promise(setImmediate);
  const selection = app.reports.at(-1).confirmation;
  assert.notEqual(selection.id, offered.id);
  assert.deepEqual(await app.popupMessage({
    ...base, id: offered.id, approved: true, selected: true,
  }), { ok: false });
  assert.deepEqual(executed, []);
  assert.deepEqual(await app.popupMessage({
    ...base, id: selection.id, approved: true, selected: true,
  }), { ok: true });
  await new Promise(setImmediate);
  assert.deepEqual(executed, [text]);
  assert.deepEqual(app.nativeFrames.slice(-2), [
    { type: "attach_approved", id: 2, document: "current-document" },
    { type: "attach_result", id: 2, document: "current-document", ok: true, result: {} },
  ]);
  assert.ok(!JSON.stringify([app.reports, app.nativeFrames]).includes(text));
});

test("worker sends the selected screenshot only to the approving popup", { timeout: 1000 }, async () => {
  let captures = 0;
  const app = setup({
    cdp(method) {
      switch (method) {
        case "DOM.getDocument": return { root: { nodeId: 1, nodeType: 9 } };
        case "Page.createIsolatedWorld": return { executionContextId: 8 };
        case "DOM.resolveNode": return { object: { objectId: "bound-document" } };
        case "Runtime.releaseObject": return {};
        case "Runtime.callFunctionOn":
          return { result: { value: { width: 200, height: 100, ratio: 1, masks: [] } } };
        case "Page.captureScreenshot":
          captures++;
          return { data: "cG5n" };
        default: assert.fail(`Unexpected CDP method: ${method}`);
      }
    },
  });
  await app.start();
  await app.startDebug();
  const { grant } = app.reports.at(-1);
  const base = { tabId: 7, documentId: "current-document", grant };
  const request = { ...base, type: "debug-run", action: "screenshot" };
  const openSelection = async () => {
    assert.deepEqual(await app.popupMessage(request), { ok: true });
    await new Promise(setImmediate);
    const confirmation = app.reports.at(-1).confirmation;
    assert.equal(confirmation.action, "screenshot");
    assert.deepEqual(confirmation.region.viewport, [200, 100]);
    return { ...base, type: "debug-confirm", id: confirmation.id, approved: true };
  };
  const declined = await openSelection();
  assert.deepEqual(await app.popupMessage({ ...declined, crop: [10, 10, 201, 90] }), { ok: false });
  await new Promise(setImmediate);
  assert.equal(captures, 0);
  const confirmed = await openSelection();
  assert.equal(captures, 0);
  const result = await app.popupMessage({ ...confirmed, crop: [10, 10, 150, 90] });
  assert.deepEqual(result, { ok: true, preview: { format: "png", data: "bG9jYWwtcHJldmlldw==" } });
  assert.equal(captures, 1);
  assert.deepEqual(app.nativeFrames, []);
  assert.ok(!JSON.stringify(app.reports).includes(result.preview.data));
});
