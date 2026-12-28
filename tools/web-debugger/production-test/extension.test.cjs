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

function setup({ deferHandshake = false, senderDocument = "current-document", collectorStarts = true } = {}) {
  const tab = { id: 7, active: true, url };
  const window = new EventTarget();
  const onConnect = events();
  const onUpdated = events();
  const calls = [];
  const reports = [];
  const timers = new Map();
  let nextTimer = 0;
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
  vm.runInNewContext(read("worker.js"), {
    ...clock,
    URL, crypto: { randomUUID: () => "test-token" },
    chrome: {
      runtime: { onConnect, getURL: () => popupUrl },
      tabs: { get: async (id) => id === tab.id && tab, onUpdated, onRemoved: events(), onReplaced: events() },
      scripting: {
        async executeScript({ target, world, func, args }) {
          calls.push(structuredClone({ target, world }));
          assert.equal(target.tabId, tab.id);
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
  const [popup, server] = ports("popup", { url: popupUrl });
  onConnect.emit(server);
  popup.onMessage.addListener((report) => reports.push(report));
  popup.postMessage({ action: "view", tabId: tab.id });

  return {
    tab, window, reports, calls, fireTimers,
    async completeHandshake() {
      onConnect.emit(relayPort);
      await new Promise(setImmediate);
    },
    async start(expectedUrl = url) {
      popup.postMessage({ action: "start", expectedUrl });
      await new Promise(setImmediate);
    },
    stop: () => popup.postMessage({ action: "stop" }),
    navigate: () => onUpdated.emit(tab.id, { status: "loading" }),
    disconnect: () => {
      pagePort.disconnect();
      pagePort.onDisconnect.emit();
    },
  };
}

test("manifest grants only temporary access and wires the production entry points", () => {
  const manifest = JSON.parse(read("manifest.json"));
  assert.equal(manifest.name, "Polter Web Debugger");
  assert.equal(manifest.version, "0.1.0");
  assert.deepEqual(manifest.permissions, ["activeTab", "scripting"]);
  assert.equal(manifest.host_permissions, undefined);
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
  assert.deepEqual(app.reports.at(-1), { phase: "running", count: 0 });

  app.window.dispatchEvent(new Event("error"));
  app.fireTimers(250);
  assert.equal(app.reports.at(-1).count, 0);
  app.window.dispatchEvent(new PageError("error"));
  app.window.dispatchEvent(new PageError("unhandledrejection"));
  assert.deepEqual(app.reports.at(-1), { phase: "running", count: 0 });
  app.fireTimers(250);
  assert.deepEqual(app.reports.at(-1), { phase: "running", count: 2 });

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
