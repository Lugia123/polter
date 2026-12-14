import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
const root = new URL('../../../plugins/web-agent/chrome-extension/', import.meta.url);
let instance = 0;
function setup(t, page) {
  const html = readFileSync(new URL(page, root), 'utf8');
  const elements = Object.fromEntries([...html.matchAll(/\bid="([^"]+)"/g)].map(([,id]) => [id, {
    textContent: '', dataset: {}, disabled: false,
    addEventListener(type, handler) { this[type] = handler; },
  }]));
  const previous = { document: globalThis.document, chrome: globalThis.chrome };
  t.after(() => {
    for (const [key, value] of Object.entries(previous)) {
      if (value === undefined) delete globalThis[key]; else globalThis[key] = value;
    }
  });
  globalThis.document = { getElementById: id => elements[id] };
  return elements;
}
const pages = ['popup.html', 'settings.html'];
function diagnosticFixture(t, page) {
  const el = setup(t, page);
  const calls = [];
  const runtime = { id:'kfncngcfohmfhebnnpfickijiefheieb', sendNativeMessage(host, request, callback) {
    calls.push({host, request, callback});
  } };
  globalThis.chrome = { runtime };
  return { el, calls, runtime };
}
const loadDiagnostics = async page => {
  const html = readFileSync(new URL(page, root), 'utf8');
  for (const [, script] of html.matchAll(/<script type="module" src="([^"]+)"><\/script>/g)) {
    await import(new URL(script + '?ui=' + instance++, root));
  }
};
const settle = () => new Promise(resolve => setImmediate(resolve));
function start(el) {
  assert.equal(el['probe-button'].disabled, false, 'button must allow an explicit retry');
  el['probe-button'].click();
  assert.equal(el['probe-status'].textContent, '探测中');
  assert.equal(el['probe-status'].dataset.state, 'probing');
  assert.equal(el['probe-button'].disabled, true);
  assert.equal(el['probe-time'].textContent, '检测时间：检测中');
}
function expectResult(el, label, state) {
  assert.equal(el['probe-status'].textContent, label);
  assert.equal(el['probe-status'].dataset.state, state);
  assert.equal(el['probe-button'].disabled, false);
  assert.match(el['probe-time'].textContent, /^检测时间：(?!检测中|尚未检测).+/);
}
for (const page of pages) {
  test(page + ' diagnostics are idle until click, fixed response is not model connection', async t => {
    const { el, calls } = diagnosticFixture(t, page);
    await loadDiagnostics(page);
    assert.equal(calls.length, 0);
    assert.equal(el['extension-status'].textContent, '');
    start(el);
    assert.equal(el['extension-status'].textContent, 'Chrome 扩展：当前运行的扩展 ID 匹配');
    assert.deepEqual(calls.map(c => c.request), [{type:'version'}]);
    calls[0].callback({protocol:1, version:'0.1.0'});
    await settle();
    assert.deepEqual(calls.map(c => c.request), [{type:'version'}, {type:'status'}]);
    calls[1].callback({protocol:1, status:'not-connected'});
    await settle();
    expectResult(el, '本机固定探针已应答', 'ready');
    assert.match(el['probe-detail'].textContent, /^host protocol 1 · version 0\.1\.0 · status not-connected；不验证发布者或模型身份$/);
  });

  test(page + ' diagnostic host failure and invalid status recover the button', async t => {
    const { el, calls, runtime } = diagnosticFixture(t, page);
    await loadDiagnostics(page);
    assert.equal(calls.length, 0);
    start(el);
    runtime.lastError = { message: 'private transport detail' };
    calls[0].callback(undefined);
    delete runtime.lastError;
    await settle();
    expectResult(el, '本机探针未连接', 'not_connected');
    assert.doesNotMatch(el['probe-detail'].textContent, /private transport detail/);
    assert.deepEqual(calls.map(c => c.request), [{type:'version'}]);
    start(el);
    calls[1].callback({protocol:1, version:'0.1.0'});
    await settle();
    calls[2].callback({protocol:1, status:'unknown'});
    await settle();
    expectResult(el, '不可用', 'unavailable');
    assert.deepEqual(calls.map(c => c.request), [{type:'version'}, {type:'version'}, {type:'status'}]);
    assert.match(el['probe-detail'].textContent, /未知的 status/);
  });

  test(page + ' incompatible probe stops before status and permits retry', async t => {
    const { el, calls } = diagnosticFixture(t, page);
    await loadDiagnostics(page);
    assert.equal(calls.length, 0);
    start(el);
    calls[0].callback({protocol:2, version:'0.1.0'});
    await settle();
    expectResult(el, '版本不兼容', 'incompatible');
    assert.match(el['probe-detail'].textContent, /protocol/);
    assert.deepEqual(calls.map(c => c.request), [{type:'version'}]);
    start(el);
    calls[1].callback({protocol:1, version:'0.1.0'});
    await settle();
    calls[2].callback({protocol:1, status:'not-connected'});
    await settle();
    expectResult(el, '本机固定探针已应答', 'ready');
    assert.deepEqual(calls.map(c => c.request), [{type:'version'}, {type:'version'}, {type:'status'}]);
  });
}
