"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const vm = require("node:vm");
const fs = require("node:fs");

require("../../plugins/web-debugger/chrome-extension/diagnostics.js");

function setup(overrides = {}, factory = globalThis.PolterDiagnostics) {
  const replies = {
    "Page.getFrameTree": { frameTree: { frame: { id: "top", url: "https://example.test/" } } },
    "DOM.getDocument": { root: { nodeId: 1, nodeType: 9 } },
    "DOM.querySelector": { nodeId: 2 },
    "DOM.describeNode": {
      node: { localName: "input", childNodeCount: 0, attributes: ["value", "private", "data-polter-state", "error"] },
    },
    "CSS.getComputedStyleForNode": {
      computedStyle: [
        { name: "display", value: "grid" }, { name: "width", value: "42.5px" },
        { name: "background-image", value: "url(https://example.test/private)" },
        { name: "font-size", value: "private" },
      ],
    },
    "Performance.getMetrics": {
      metrics: [{ name: "TaskDuration", value: 0.2 }, { name: "private", value: 1 }],
    },
    "Page.captureScreenshot": { data: "cG5n" },
    "Page.createIsolatedWorld": { executionContextId: 8 },
    "DOM.resolveNode": { object: { objectId: "node" } },
    "Runtime.callFunctionOn": { result: { value: true } },
    ...overrides,
  };
  const calls = [];
  const diagnostics = factory.create({
    async send(method, params) {
      calls.push([method, params]);
      const reply = replies[method];
      return typeof reply === "function" ? reply(params) : reply ?? {};
    },
  });
  return { ...diagnostics, calls };
}

test("rejects arbitrary methods, target overrides and caller-supplied authorization before sending", async () => {
  const { run, calls } = setup();
  await assert.rejects(run("Runtime.evaluate", { expression: "secret()" }), /Unsupported/);
  await assert.rejects(run("dom", { selector: "input", sessionId: "child" }), /Unsupported/);
  await assert.rejects(run("screenshot", { approved: true }), /Unsupported/);
  await assert.rejects(run("click", { selector: "" }), /Invalid selector/);
  await assert.rejects(run("click", { selector: "button" }), /requires approval/i);
  await assert.rejects(run("input", { selector: "input", text: "private" }), /requires approval/i);
  assert.deepEqual(calls, []);
});

test("Console keeps only bounded event types from the default top-frame context", async () => {
  const { run, onEvent, calls } = setup();
  assert.deepEqual(await run("console"), []);
  for (const [id, frameId, isDefault] of [[1, "top", true], [2, "child", true], [3, "top", false]]) {
    onEvent("Runtime.executionContextCreated", { context: { id, auxData: { frameId, isDefault } } });
    onEvent("Runtime.consoleAPICalled", {
      executionContextId: id, timestamp: Date.now(), type: "error", args: [{ value: "private" }],
      stackTrace: { callFrames: [{ lineNumber: 3, columnNumber: 0, url: "private" }] },
    });
  }
  onEvent("Runtime.consoleAPICalled", { executionContextId: 1, timestamp: 0, type: "warn" });
  const first = await run("console");
  assert.deepEqual(first, [{ level: "error", sequence: 1, lineNumber: 3, columnNumber: 0 }]);
  assert.equal(first.truncated, false);
  for (let i = 0; i < 101; i++) {
    onEvent("Runtime.exceptionThrown", {
      timestamp: Date.now(), exceptionDetails: { executionContextId: 1, text: "private" },
    });
  }
  const retained = await run("console");
  assert.deepEqual(retained, Array.from({ length: 100 }, (_, index) => ({
    level: "exception", sequence: index + 3,
  })));
  assert.equal(retained.truncated, true);
  assert.equal(calls.filter(([method]) => method === "Runtime.enable").length, 1);
});

test("Network keeps allowlisted top-frame response summaries", async () => {
  const { run, onEvent } = setup();
  await run("network");
  for (const frameId of ["top", "child"]) {
    onEvent("Network.requestWillBeSent", {
      requestId: frameId, frameId, timestamp: 10,
      request: {
        method: "POST", url: "https://user:secret@example.test/account/private?token=secret",
        headers: { Cookie: "private" }, postData: "private",
      },
    });
    onEvent("Network.responseReceived", {
      requestId: frameId, frameId, timestamp: 10.2,
      response: { status: 422, headers: { "X-Request-ID": "p0-17", "Set-Cookie": "private" } },
    });
  }
  for (const [requestId, origin] of [["local", "https://example.test"], ["foreign", "https://other.test"]]) {
    onEvent("Network.requestWillBeSent", {
      requestId, frameId: "top", timestamp: 20,
      request: { method: "POST", url: origin + "/save?secret=private" },
    });
    onEvent("Network.loadingFailed", {
      requestId, timestamp: 20.2, errorText: "net::ERR_NAME_NOT_RESOLVED",
    });
  }
  assert.deepEqual(await run("network"), [{
    method: "POST", route: "/:segment/:segment", status: 422, durationMs: 200, requestId: "p0-17",
  }, {
    method: "POST", route: "/:segment", routeLabel: "save", failed: "dns", durationMs: 200,
  }, {
    method: "POST", route: "/:segment", failed: "dns", durationMs: 200,
  }]);
});

test("DOM, CSS and performance return allowlisted fields", async () => {
  const { run, calls } = setup();
  assert.deepEqual(await run("dom", { selector: "input" }), { tag: "input", childCount: 0, state: "error" });
  assert.deepEqual(await run("css", { selector: "input" }), { display: "grid", width: "42.5px" });
  assert.deepEqual(await run("performance"), { TaskDuration: 0.2 });
  assert.ok(calls.some(([method, params]) =>
    method === "DOM.getDocument" && params.depth === 0 && params.pierce === false));
});

test("DOM summary counts exactly three selectors on the bound document", async () => {
  const selectors = [];
  const counts = new Map([["*", 9], ["a[href]", 2], ["form", 1]]);
  const document = {
    querySelectorAll(selector) {
      selectors.push(selector);
      return { length: counts.get(selector) };
    },
  };
  const { run, calls } = setup({
    "Runtime.callFunctionOn": ({ functionDeclaration }) => {
      const operation = vm.runInNewContext(`(${functionDeclaration})`, { document });
      assert.equal(operation.call({}), null);
      return { result: { value: operation.call(document) } };
    },
  });
  assert.deepEqual(await run("domSummary"), { elements: 9, links: 2, forms: 1 });
  assert.deepEqual(selectors, ["*", "a[href]", "form"]);
  assert.ok(calls.some(([method, params]) =>
    method === "DOM.resolveNode" && params.nodeId === 1 && params.executionContextId === 8));
  await assert.rejects(run("domSummary", { selector: "iframe" }), /Unsupported/);
  counts.set("*", 2 ** 32);
  await assert.rejects(run("domSummary"), /Invalid DOM summary/);
});

function interactionFixture({ type = "text", marked = false, origin = "https://example.test", sensitive = false } = {}) {
  const effects = [];
  const mutations = [];
  const document = {
    visibilityState: "visible", baseURI: "https://example.test/",
    querySelector: () => null,
    querySelectorAll: () => [node],
    elementFromPoint: () => node,
    getElementsByTagName: () => [node],
  };
  const rect = { left: 10, top: 20, width: 40, height: 16, right: 50, bottom: 36, x: 10, y: 20 };
  class HTMLElement {
    ownerDocument = document;
    isConnected = true;
    autocomplete = "off";
    id = "test-field";
    name = "test-field";
    form = {
      action: origin + "/save", target: "_self",
      getAttribute: () => null, querySelector: () => null,
    };
    closest() { return sensitive ? this : null; }
    matches() { return false; }
    contains(other) { return other === this; }
    getRootNode() { return document; }
    getClientRects() { return [rect]; }
    getBoundingClientRect() { return rect; }
    getAttribute(name) { return name === "data-polter-input" && marked ? "test" : null; }
    click() { effects.push("click"); }
    dispatchEvent(event) { effects.push(event.type); }
  }
  class HTMLInputElement extends HTMLElement {
    localName = "input";
    type = type;
    set value(value) { effects.push(value); }
  }
  class HTMLButtonElement extends HTMLElement {}
  class HTMLTextAreaElement extends HTMLElement {}
  let node = new HTMLInputElement();
  const world = vm.createContext({
    document, location: new URL(document.baseURI), URL, Event, performance,
    innerWidth: 200, innerHeight: 100, scrollX: 0, scrollY: 0, devicePixelRatio: 1,
    visualViewport: { scale: 1, offsetLeft: 0, offsetTop: 0 },
    HTMLElement, HTMLInputElement, HTMLButtonElement, HTMLTextAreaElement,
    getComputedStyle: () => ({ visibility: "visible", pointerEvents: "auto", display: "block" }),
    MutationObserver: class {
      observe() {}
      disconnect() {}
      takeRecords() { return mutations.splice(0); }
    },
    addEventListener() {}, removeEventListener() {}, setTimeout() {}, clearTimeout() {},
  });
  const fixture = setup({
    "Runtime.callFunctionOn": ({ functionDeclaration, arguments: args, objectId }) => {
      assert.equal(objectId, "node");
      const operation = vm.runInContext(`(${functionDeclaration})`, world);
      return { result: { value: operation.call(node, ...args.map(({ value }) => value)) } };
    },
  });
  return {
    ...fixture, effects,
    replace: () => { node = new HTMLInputElement(); },
    mutate: () => mutations.push({ target: node, addedNodes: [], removedNodes: [] }),
  };
}

test("approval binds a marked or unmarked input to one node and keeps text out of source and confirmation", async () => {
  for (const marked of [true, false]) {
    const { run, calls, effects } = interactionFixture({ marked });
    const text = 'uniqueInput"); throw Error("private';
    let confirmations = 0;
    const result = await run("input", { selector: "input", text }, async (options) => {
      confirmations++;
      assert.deepEqual(structuredClone(options), {
        control: { tag: "input", type: "text", rect: [10, 20, 40, 16], viewport: [200, 100] },
      });
      assert.deepEqual(effects, []);
      return true;
    });
    assert.deepEqual(result, {});
    assert.equal(confirmations, 1);
    assert.deepEqual(effects, [text, "input"]);
    const [prepare, execute] = calls.filter(([method]) => method === "Runtime.callFunctionOn").map(([, args]) => args);
    assert.equal(prepare.functionDeclaration, execute.functionDeclaration);
    assert.ok(!prepare.functionDeclaration.includes(text));
    const token = prepare.arguments[3].value;
    assert.equal(typeof token, "string");
    assert.deepEqual(prepare.arguments.map(({ value }) => value), ["prepare", "input", "input", token]);
    assert.deepEqual(execute.arguments.map(({ value }) => value), ["execute", "input", "input", token, text]);
    assert.ok(calls.filter(([method]) => method === "DOM.resolveNode").every(([, params]) =>
      params.nodeId === 2 && params.executionContextId === 8));
    assert.ok(calls.some(([method, params]) =>
      method === "Page.createIsolatedWorld" && params.worldName === "PolterDiagnostics"));
  }
});

test("an unmarked control requires confirmation and a replacement cannot inherit it", async () => {
  const denied = interactionFixture({ type: "button" });
  await assert.rejects(denied.run("click", { selector: "input" }, async () => false), /denied/i);
  assert.deepEqual(denied.effects, []);
  assert.deepEqual(denied.calls.filter(([method]) => method === "Runtime.callFunctionOn")
    .map(([, params]) => params.arguments[0].value), ["prepare", "cancel"]);

  const approved = interactionFixture({ type: "button" });
  assert.deepEqual(await approved.run("click", { selector: "input" }, async () => true), {});
  assert.deepEqual(approved.effects, ["click"]);

  const changed = interactionFixture({ type: "button" });
  await assert.rejects(changed.run("click", { selector: "input" }, async () => {
    changed.replace();
    return true;
  }), /no longer eligible/i);
  assert.deepEqual(changed.effects, []);

  const mutated = interactionFixture({ type: "button" });
  await assert.rejects(mutated.run("click", { selector: "input" }, async () => {
    mutated.mutate();
    return true;
  }), /no longer eligible/i);
  assert.deepEqual(mutated.effects, []);
});

test("sensitive and cross-site controls never reach confirmation or execution", async () => {
  for (const [action, properties] of [
    ["input", { type: "password", marked: true }],
    ["input", { sensitive: true }],
    ["click", { type: "file" }],
    ["click", { type: "submit", origin: "https://other.test" }],
  ]) {
    const { run, effects } = interactionFixture(properties);
    const args = action === "input" ? { selector: "input", text: "private" } : { selector: "input" };
    await assert.rejects(run(action, args, async () => {
      assert.fail("An ineligible control must never be offered for approval");
    }), /denied/i);
    assert.deepEqual(effects, []);
  }
});

const crop = [10, 15, 150, 95];
const layout = { width: 200, height: 100, ratio: 2, masks: [[0, 10, 36, 55], [80, 40, 130, 90]], crop };
const layoutReply = (value) => ({ result: { value } });

test("screenshot returns only the confirmed crop with opaque pixel masks", async () => {
  for (const marked of [true, false]) {
    const painted = [];
    class Canvas {
      constructor(width, height) {
        assert.equal(width, 280);
        assert.equal(height, 160);
      }
      getContext() {
        return {
          drawImage: (_image, x, y) => painted.push(["draw", x, y]),
          set fillStyle(color) { assert.equal(color, "#000000"); },
          fillRect: (...rect) => painted.push(rect),
        };
      }
      async convertToBlob() {
        assert.deepEqual(painted, [["draw", -20, -30], [-20, -10, 72, 90], [140, 50, 100, 100]]);
        return new Blob(["reencoded"]);
      }
    }
    const sandbox = {
      atob, btoa, Blob, OffscreenCanvas: Canvas,
      createImageBitmap: async () => ({ width: 400, height: 200, close() {} }),
    };
    const rect = { left: 10, top: 15, right: 150, bottom: 95, width: 140, height: 80 };
    const region = {
      isConnected: true, hasAttribute: (key) => marked && key === "data-polter-screenshot",
      getClientRects: () => [rect], getBoundingClientRect: () => rect,
    };
    let hit = region;
    let replaceDuringCapture = false;
    const document = {
      readyState: "complete", fonts: { status: "loaded" }, visibilityState: "visible",
      querySelector: () => null,
      getAnimations: () => [],
      elementFromPoint: () => hit,
      querySelectorAll(selector) {
        if (selector === "[data-polter-screenshot]") return marked ? [region] : [];
        assert.ok(selector.split(",").includes("form"));
        assert.ok(selector.split(",").includes("iframe"));
        return [
          { left: 2, top: 26, right: 20, bottom: 39, width: 18, height: 13 },
          { left: 96, top: 56, right: 114, bottom: 74, width: 18, height: 18 },
        ].map((rect) => ({ getClientRects: () => [rect] }));
      },
    };
    const noop = () => {};
    const world = vm.createContext({
      document, innerWidth: 200, innerHeight: 100, devicePixelRatio: 2,
      visualViewport: { scale: 1, offsetLeft: 0, offsetTop: 0, addEventListener: noop, removeEventListener: noop },
      getComputedStyle: () => ({
        visibility: "visible", content: "none", filter: "none", transform: "none", scale: "none",
        rotate: "none", translate: "none", textShadow: "none", getPropertyValue: () => "none",
      }),
      MutationObserver: class { observe() {} disconnect() {} takeRecords() { return []; } },
      addEventListener: noop, removeEventListener: noop, requestAnimationFrame: noop,
      cancelAnimationFrame: noop, setTimeout: noop, clearTimeout: noop,
    });
    vm.runInNewContext(fs.readFileSync(require.resolve(
      "../../plugins/web-debugger/chrome-extension/diagnostics.js"), "utf8"), sandbox);
    const { run, calls } = setup({
      "Page.captureScreenshot": () => {
        if (replaceDuringCapture) hit = { ...region };
        return { data: "cG5n" };
      },
      "Runtime.callFunctionOn": ({ functionDeclaration, arguments: args }) => {
        const operation = vm.runInContext(`(${functionDeclaration})`, world);
        return layoutReply(operation.call(document, ...args.map(({ value }) => value)));
      },
    }, sandbox.PolterDiagnostics);
    const result = await run("screenshot", {}, async (options) => {
      assert.deepEqual(structuredClone(options), {
        viewport: [200, 100], suggestedCrop: marked ? crop : undefined,
      });
      assert.ok(!calls.some(([method]) => method === "Page.captureScreenshot"));
      return crop;
    });
    assert.equal(result.format, "png");
    assert.equal(atob(result.data), "reencoded");
    assert.deepEqual(structuredClone(calls.filter(([method]) => method === "Runtime.callFunctionOn")
      .map(([, params]) => params.arguments.map(({ value }) => value))), [["start"], ["check", crop], ["finish"]]);
    assert.deepEqual(JSON.parse(JSON.stringify(calls.find(([method]) => method === "Page.captureScreenshot"))),
      ["Page.captureScreenshot", {
        format: "png", fromSurface: true, captureBeyondViewport: false,
      }]);
    if (!marked) {
      const captures = () => calls.filter(([method]) => method === "Page.captureScreenshot").length;
      await assert.rejects(run("screenshot"), /requires approval/i);
      await assert.rejects(run("screenshot", {}, async () => null), /redaction could not be confirmed/);
      await assert.rejects(run("screenshot", {}, async () => {
        world.innerWidth--;
        return crop;
      }), /redaction could not be confirmed/);
      assert.equal(captures(), 1);
      world.innerWidth++;
      replaceDuringCapture = true;
      await assert.rejects(run("screenshot", {}, async () => crop), /redaction could not be confirmed/);
      assert.equal(captures(), 2);
    }
  }
});

test("screenshot refuses shadow content and changes in the capture window", async () => {
  const shadow = setup({
    "Runtime.callFunctionOn": () => layoutReply(layout),
    "DOM.getDocument": ({ pierce }) => ({ root: {
      nodeId: 1, nodeType: 9, children: pierce ? [{ shadowRoots: [{ shadowRootType: "closed" }] }] : [],
    } }),
  });
  await assert.rejects(shadow.run("screenshot", {}, async () => crop), /redaction could not be confirmed/);
  assert.ok(!shadow.calls.some(([method]) => method === "Page.captureScreenshot"));

  const changed = setup({
    "Runtime.callFunctionOn": ({ arguments: args }) => layoutReply(["start", "check"].includes(args[0].value) ? layout : null),
  });
  await assert.rejects(changed.run("screenshot", {}, async () => crop), /redaction could not be confirmed/);
  assert.ok(changed.calls.some(([method]) => method === "Page.captureScreenshot"));
});

test("dispose rejects an in-flight screenshot and further reads", { timeout: 1000 }, async () => {
  let finish;
  let started;
  const result = new Promise((resolve) => { finish = resolve; });
  const capturing = new Promise((resolve) => { started = resolve; });
  const { run, dispose } = setup({
    "Runtime.callFunctionOn": () => layoutReply(layout),
    "Page.captureScreenshot": () => {
      started();
      return result;
    },
  });
  const screenshot = run("screenshot", {}, async () => crop);
  await capturing;
  dispose();
  finish({ data: "private" });
  await assert.rejects(screenshot, /session ended/);
  await assert.rejects(run("console"), /session ended/);
});
