const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

function modules() {
  const context = vm.createContext({ URL, TextEncoder, performance, setTimeout, clearTimeout });
  for (const file of ["diagnostics.js", "breakpoints.js", "debug-native.js"]) {
    const path = join(__dirname, "../chrome-extension", file);
    vm.runInContext(readFileSync(path, "utf8"), context, { filename: path });
  }
  return context;
}

function portFor(api, run, scope = "control") {
  const frames = [];
  let receive;
  const port = {
    onMessage: { addListener(listener) { receive = listener; } },
    onDisconnect: { addListener() {} },
    postMessage(frame) { frames.push(structuredClone(frame)); },
    disconnect() {},
  };
  const channel = api.openAttach({
    chrome: { runtime: { connectNative: () => port } },
    document: "doc", scope,
    run, onReady() {}, onStop() {},
  });
  receive({ type: "attach_ready", ok: true });

  let id = 0;
  return {
    async request(action, args = {}) {
      receive({ type: "attach_run", id: ++id, document: "doc", action, args });
      await new Promise(setImmediate);
      return frames.at(-1);
    },
    stop: channel.stop, frames,
  };
}

test("attach scripts keep whole 16 KiB pages and reject a cursor from another grant", async () => {
  const { PolterBreakpoints, PolterDebugNative } = modules();
  const debug = PolterBreakpoints.create({ async send() {} });
  for (let i = 0; i < 80; i++) debug.onEvent("Debugger.scriptParsed", {
    scriptId: `script-${i}`, url: `https://example.test/${"a".repeat(500)}`,
  });
  const run = (action, args) => debug.run(action, args);
  const grant = portFor(PolterDebugNative, run);
  const other = portFor(PolterDebugNative, run);
  try {
    const first = await grant.request("scripts");
    assert.equal(first.result.truncated, true);
    assert.equal(first.result.nextCursor, first.result.scripts.length);
    assert.ok(first.result.nextCursor > 0);
    assert.deepEqual(await other.request("scripts", { cursor: first.result.nextCursor }), { type: "attach_stop" });

    let offset = 0;
    let page = first;
    const ids = [];
    for (;;) {
      assert.ok(Buffer.byteLength(JSON.stringify(page)) <= 16 * 1024);
      ids.push(...page.result.scripts.map((script) => script.scriptId));
      const next = page.result.nextCursor;
      if (next === undefined) break;
      assert.equal(next, offset + page.result.scripts.length);
      assert.ok(next > offset && next < 80);
      offset = next;
      page = await grant.request("scripts", { cursor: next });
    }
    assert.deepEqual(ids, Array.from({ length: 80 }, (_, i) => `script-${i}`));
    assert.equal(page.result.truncated, false);
  } finally {
    grant.stop();
    other.stop();
  }
});

test("attach reports local caps, sanitizes stack names and counts selector scalars", async () => {
  const { PolterBreakpoints, PolterDiagnostics, PolterDebugNative } = modules();
  const debug = PolterBreakpoints.create({ async send() {} });
  for (let i = 0; i <= 4096; i++) debug.onEvent("Debugger.scriptParsed", {
    scriptId: `s${i}`, url: "https://example.test/",
  });
  const tail = await debug.run("scripts", { cursor: 4095 });
  assert.equal(tail.scripts.length, 1);
  assert.equal(tail.truncated, true);

  debug.onEvent("Debugger.paused", { callFrames: Array.from({ length: 65 }, () => ({
    functionName: "\n" + "a".repeat(255) + "😀",
    location: { scriptId: "s0", lineNumber: 0 },
  })) });
  const stack = await debug.run("stack");
  assert.equal(stack.truncated, true);
  assert.equal(stack.frames.length, 64);
  assert.equal(stack.frames[0].functionName, "a".repeat(255));
  assert.equal(Object.hasOwn(stack.frames[0], "columnNumber"), false);

  const grant = portFor(PolterDebugNative, (action, args) => debug.run(action, args));
  try {
    const page = await grant.request("stack");
    assert.equal(page.result.truncated, true);
    assert.equal(Object.hasOwn(page.result.frames[0], "columnNumber"), false);
  } finally {
    grant.stop();
  }
  const tailGrant = portFor(PolterDebugNative, async () => tail);
  try {
    const { result } = await tailGrant.request("scripts");
    assert.equal(result.truncated, true);
    assert.equal(Object.hasOwn(result, "nextCursor"), false);
  } finally {
    tailGrant.stop();
  }
  assert.equal(PolterDiagnostics.validSelector("#" + "😀".repeat(511)), true);
  assert.equal(PolterDiagnostics.validSelector("#" + "😀".repeat(512)), false);
  assert.equal(PolterDiagnostics.validSelector("#\ud800"), false);
});


test("attach interactions require their own scope and matching approval before success", async () => {
  const { PolterDebugNative } = modules();
  const denied = portFor(PolterDebugNative, async () => ({}), "interact");
  const approved = portFor(PolterDebugNative, async (_action, _args, _authorize, approve) => {
    approve();
    return {};
  }, "interact");
  const observe = portFor(PolterDebugNative, async () => assert.fail("unexpected execution"), "observe");
  try {
    const args = { selector: "#control", text: "fixture" };
    assert.deepEqual(await denied.request("input", args), { type: "attach_result", id: 1, document: "doc", ok: false });
    assert.deepEqual(await approved.request("input", args), { type: "attach_result", id: 1, document: "doc", ok: true, result: {} });
    assert.deepEqual(approved.frames.at(-2), { type: "attach_approved", id: 1, document: "doc" });
    assert.ok(!JSON.stringify(approved.frames).includes(args.text));
    assert.deepEqual(await observe.request("input", args), { type: "attach_stop" });
  } finally {
    denied.stop();
    approved.stop();
    observe.stop();
  }
});

test("attach interaction closes on uncertain execution without returning the input or retrying", async () => {
  const { PolterDebugNative } = modules();
  let executions = 0;
  const connection = portFor(PolterDebugNative, async (_action, _args, _authorize, approve) => {
    executions++;
    approve();
    throw new Error("CDP reply unavailable");
  }, "interact");
  try {
    const args = { selector: "#control", text: "private fixture text" };
    assert.deepEqual(await connection.request("input", args), { type: "attach_stop" });
    assert.deepEqual(connection.frames.at(-2), { type: "attach_approved", id: 1, document: "doc" });
    await connection.request("input", args);
    assert.equal(executions, 1);
    assert.ok(!JSON.stringify(connection.frames).includes(args.text));
  } finally {
    connection.stop();
  }
});
