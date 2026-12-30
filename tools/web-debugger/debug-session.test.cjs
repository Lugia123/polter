const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const extension = join(__dirname, "../../plugins/web-debugger/chrome-extension");
const url = "https://example.test/";
const scope = { tabId: 12, documentId: "document_a", url };

function event() {
  let callback;
  return {
    addListener(listener) { callback = listener; },
    emit(...args) { callback(...args); },
  };
}

function setup(hostName = "com.polter.web_debugger.debug") {
  const onDetach = event();
  const onEvent = event();
  const nativeMessage = event();
  const nativeDisconnect = event();
  const frame = { id: "root", loaderId: "a" };
  const calls = [];
  const phases = [];
  const frames = [];
  let documentId = scope.documentId;
  const native = {
    onMessage: nativeMessage, onDisconnect: nativeDisconnect,
    postMessage: (message) => frames.push(structuredClone(message)),
    disconnect: () => calls.push("native.disconnect"),
  };
  const chrome = {
    tabs: { get: async () => ({ active: true, url }) },
    runtime: {
      connectNative(host) {
        assert.equal(host, hostName);
        return native;
      },
    },
    scripting: {
      executeScript: async () => [{ frameId: 0, documentId, result: true }],
    },
    debugger: {
      onDetach, onEvent,
      async attach(target) {
        assert.deepEqual(structuredClone(target), { tabId: scope.tabId });
        calls.push("attach");
      },
      async detach() { calls.push("detach"); },
      async sendCommand(target, method, args) {
        assert.deepEqual(structuredClone(target), { tabId: scope.tabId });
        calls.push(method);
        if (method === "Page.getFrameTree") return { frameTree: { frame: { ...frame } } };
        if (method === "Debugger.enable") {
          const script = (scriptId, frameId, source = target) => onEvent.emit(source, "Debugger.scriptParsed", {
            scriptId, url: "https://example.test/script.js?secret=x",
            executionContextAuxData: { frameId, isDefault: true },
          });
          script("main", "root");
          script("child", "iframe");
          script("other", "root", { tabId: 99 });
          script("session", "root", { tabId: scope.tabId, sessionId: "other" });
        }
        if (method === "Debugger.setBreakpoint") {
          return { breakpointId: "bp", actualLocation: args.location };
        }
        return {};
      },
    },
  };
  const context = vm.createContext({
    URL, TextEncoder, performance, setTimeout, clearTimeout,
  });
  for (const name of ["diagnostics.js", "breakpoints.js", "debug-session.js", "debug-native.js"]) {
    vm.runInContext(readFileSync(join(extension, name), "utf8"), context, { filename: name });
  }
  context.PolterDiagnostics = {
    ...context.PolterDiagnostics,
    create: ({ send }) => ({
      run: () => send("Runtime.evaluate", { expression: "1" }),
      onEvent() {},
      dispose() {},
    }),
  };
  const session = context.PolterDebugSession.create({
    chrome, onChange: (_tabId, phase) => phases.push(phase),
  });
  return {
    session, chrome, onDetach, onEvent, calls, phases, frame, frames, nativeMessage, nativeDisconnect,
    nativeOpen: (options) => context.PolterDebugNative.open({ chrome, document: scope.documentId, ...options }),
    nativeAttach: (options) => context.PolterDebugNative.openAttach({ chrome, document: scope.documentId, ...options }),
    changeDocument: (id) => { documentId = id; },
  };
}

test("manual authorization, root-only scripts and owned breakpoints", async () => {
  const { session, calls, onEvent } = setup();
  assert.equal(session.get(scope.tabId, scope.documentId), null);
  assert.deepEqual(calls, []);
  await session.start(scope);
  const current = session.get(scope.tabId, scope.documentId);
  const scripts = await session.run(current, "scripts");
  assert.deepEqual(structuredClone(scripts), [{ scriptId: "main", url: "https://example.test/script.js" }]);
  await assert.rejects(session.run(current, "setBreakpoint", { scriptId: "child", lineNumber: 0 }));
  await assert.rejects(session.run(current, "setBreakpoint", {
    scriptId: "main", lineNumber: 0, condition: "globalThis.secret",
  }));
  await assert.rejects(session.run(current, "removeBreakpoint", { breakpointId: "foreign" }));
  const { breakpointId } = await session.run(current, "setBreakpoint", { scriptId: "main", lineNumber: 2 });
  onEvent.emit({ tabId: scope.tabId }, "Debugger.paused", {
    callFrames: [
      { functionName: "main", location: { scriptId: "main", lineNumber: 2 } },
      { functionName: "child", location: { scriptId: "child", lineNumber: 1 } },
    ],
  });
  const { frames } = await session.run(current, "stack");
  assert.equal(frames.length, 1);
  await session.run(current, "stepOver");
  assert.ok(calls.includes("Debugger.stepOver"));
  await assert.rejects(session.run(current, "resume"));
  await session.run(current, "removeBreakpoint", { breakpointId });
  assert.ok(calls.includes("Debugger.removeBreakpoint"));
  session.stop(scope.tabId);
});

test("Chrome detachment clears the grant and requires another manual start", async () => {
  const { session, calls, onDetach, phases } = setup();
  await session.start(scope);
  const current = session.get(scope.tabId, scope.documentId);
  onDetach.emit({ tabId: scope.tabId }, "canceled_by_user");
  assert.equal(session.get(scope.tabId, scope.documentId), null);
  await assert.rejects(session.run(current, "stack"));
  assert.equal(phases.at(-1), "detached");
  assert.equal(calls.filter((call) => call === "attach").length, 1);
  await session.start(scope);
  assert.notEqual(session.get(scope.tabId, scope.documentId), current);
  assert.equal(calls.filter((call) => call === "attach").length, 2);
  session.stop(scope.tabId);
});

test("a same-URL replacement blocks the command before it reaches CDP", async () => {
  const { session, calls, frame, changeDocument } = setup();
  await session.start(scope);
  const current = session.get(scope.tabId, scope.documentId);
  frame.loaderId = "b";
  changeDocument("document_b");
  await assert.rejects(session.run(current, "scripts"));
  assert.equal(calls.includes("Debugger.enable"), false);
  assert.equal(session.get(scope.tabId, scope.documentId), null);
  assert.ok(calls.includes("detach"));
});

test("a forged diagnostics action cannot send an unapproved Runtime command", async () => {
  const { session, calls } = setup();
  const evaluate = "Runtime.evaluate";
  await session.start(scope);
  const current = session.get(scope.tabId, scope.documentId);
  await assert.rejects(session.run(current, evaluate));
  // An allowed action still cannot send a CDP method outside its module whitelist.
  await assert.rejects(session.run(current, "console"));
  assert.equal(calls.includes(evaluate), false);
  session.stop(scope.tabId);
});

test("native DOM statistics require approval and end on a repeated ID", async () => {
  const { frames, nativeOpen, nativeMessage } = setup();
  let stopped = false;
  nativeOpen({
    summarize: async () => ({ elements: 12, links: 2, forms: 1, ignored: "private" }),
    onReady() {},
    onStop() { stopped = true; },
  });
  assert.deepEqual(frames, [{ type: "debug_open", document: scope.documentId }]);
  nativeMessage.emit({ type: "debug_ready", ok: true });
  const request = { type: "dom_read", id: 1, document: scope.documentId };
  nativeMessage.emit(request);
  await new Promise(setImmediate);
  assert.deepEqual(frames.at(-1), {
    type: "dom_result", id: 1, document: scope.documentId, ok: true, elements: 12, links: 2, forms: 1,
  });
  nativeMessage.emit(request);
  assert.equal(stopped, true);
  assert.deepEqual(frames.at(-1), { type: "debug_stop" });
});

test("native disconnect discards an in-flight DOM result", async () => {
  const { frames, nativeOpen, nativeMessage, nativeDisconnect } = setup();
  let complete;
  let stopped = false;
  nativeOpen({
    summarize: () => new Promise((resolve) => { complete = resolve; }),
    onReady() {},
    onStop() { stopped = true; },
  });
  nativeMessage.emit({ type: "debug_ready", ok: true });
  nativeMessage.emit({ type: "dom_read", id: 1, document: scope.documentId });
  nativeDisconnect.emit();
  complete({ elements: 12, links: 2, forms: 1 });
  await new Promise(setImmediate);
  assert.equal(stopped, true);
  assert.equal(frames.length, 1);
});

test("AI attach accepts approved breakpoints and rejects extra command fields", async () => {
  const { session, frames, calls, nativeAttach, nativeMessage } = setup("com.polter.web_debugger.attach");
  await session.start(scope);
  const current = session.get(scope.tabId, scope.documentId);
  const connection = nativeAttach({
    scope: "control",
    run: (action, args, authorize) => session.run(current, action, args, authorize),
    onReady() {},
    onStop() { session.stop(scope.tabId); },
  });
  try {
    assert.deepEqual(frames, [{ type: "attach_open", document: scope.documentId, scope: "control" }]);
    nativeMessage.emit({ type: "attach_ready", ok: true });
    const request = { type: "attach_run", document: scope.documentId };
    nativeMessage.emit({ ...request, id: 1, action: "scripts", args: {} });
    await new Promise(setImmediate);
    nativeMessage.emit({
      ...request, id: 2, action: "setBreakpoint", args: { scriptId: "main", lineNumber: 1 },
    });
    await new Promise(setImmediate);
    assert.deepEqual(frames.at(-1), {
      type: "attach_result", id: 2, document: scope.documentId, ok: true,
      result: { breakpointId: "bp", actualLocation: { scriptId: "main", lineNumber: 1, columnNumber: 0 } },
    });
    nativeMessage.emit({
      ...request, id: 3, action: "setBreakpoint", args: { scriptId: "main", lineNumber: 1, condition: "1" },
    });
    assert.equal(calls.filter((call) => call === "Debugger.setBreakpoint").length, 1);
    assert.deepEqual(frames.at(-1), { type: "attach_stop" });
    assert.equal(session.get(scope.tabId, scope.documentId), null);
  } finally {
    connection.stop();
  }
});

test("AI attach truncates complete UTF-8 records and never uses the statistics approval", async () => {
  const { frames, nativeAttach, nativeMessage } = setup("com.polter.web_debugger.attach");
  const events = Array.from({ length: 100 }, (_, index) => ({
    method: "GET", route: "/" + "页".repeat(100) + index, status: 200, durationMs: 2,
  }));
  let runs = 0;
  const options = {
    scope: "observe",
    async run(action) {
      assert.equal(action, "network");
      runs++;
      return events;
    },
    onReady() {},
    onStop() {},
  };
  const request = { type: "attach_run", document: scope.documentId, id: 1, action: "network", args: {} };
  const rejected = nativeAttach(options);
  try {
    nativeMessage.emit({ type: "debug_ready", ok: true });
    nativeMessage.emit(request);
    assert.equal(runs, 0);
    assert.deepEqual(frames.at(-1), { type: "attach_stop" });
  } finally {
    rejected.stop();
  }

  const connection = nativeAttach(options);
  try {
    nativeMessage.emit({ type: "attach_ready", ok: true });
    nativeMessage.emit(request);
    await new Promise(setImmediate);
    const response = frames.at(-1);
    const count = response.result.events.length;
    assert.ok(Buffer.byteLength(JSON.stringify(response)) <= 16384);
    assert.ok(count > 0 && count < events.length);
    assert.equal(response.result.truncated, true);
    assert.deepEqual(response.result.events, events.slice(0, count));
  } finally {
    connection.stop();
  }
});

test("observe cannot write and interact reports approval before a redacted result", async () => {
  const { frames, nativeAttach, nativeMessage } = setup("com.polter.web_debugger.attach");
  const request = {
    type: "attach_run", document: scope.documentId, id: 1, action: "input",
    args: { selector: "input", text: "private-input" },
  };
  const readOnly = nativeAttach({
    scope: "observe",
    run() { assert.fail("Read-only scope must never forward input"); },
    onReady() {}, onStop() {},
  });
  try {
    nativeMessage.emit({ type: "attach_ready", ok: true });
    nativeMessage.emit(request);
    assert.deepEqual(frames.at(-1), { type: "attach_stop" });
  } finally {
    readOnly.stop();
  }

  let attempts = 0;
  const interaction = nativeAttach({
    scope: "interact",
    async run(action, args, authorize, approve) {
      assert.equal(action, "input");
      assert.deepEqual(args, request.args);
      authorize();
      if (++attempts === 1) return {}; // A successful return without approval is still denied.
      approve();
      return {};
    },
    onReady() {}, onStop() {},
  });
  try {
    nativeMessage.emit({ type: "attach_ready", ok: true });
    nativeMessage.emit(request);
    await new Promise(setImmediate);
    assert.deepEqual(frames.at(-1), {
      type: "attach_result", id: 1, document: scope.documentId, ok: false,
    });
    nativeMessage.emit({ ...request, id: 2 });
    await new Promise(setImmediate);
    assert.deepEqual(frames.slice(-2), [
      { type: "attach_approved", id: 2, document: scope.documentId },
      { type: "attach_result", id: 2, document: scope.documentId, ok: true, result: {} },
    ]);
    assert.ok(!JSON.stringify(frames).includes(request.args.text));
  } finally {
    interaction.stop();
  }
});
