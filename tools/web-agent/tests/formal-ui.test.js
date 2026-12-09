import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { workspaceDraft, encodeWorkspace } from '../../../plugins/web-agent/chrome-extension/src/text-record.js';
const root = new URL('../../../plugins/web-agent/chrome-extension/', import.meta.url);
let instance = 0;
function setup(t, page, storage) {
  const html = readFileSync(new URL(page, root), 'utf8');
  const elements = Object.fromEntries([...html.matchAll(/\bid="([^"]+)"/g)].map(([,id]) => [id, {
    textContent: '', dataset: {}, disabled: false,
    addEventListener(type, handler) { this[type] = handler; },
  }]));
  const previous = { document: globalThis.document, chrome: globalThis.chrome, window: globalThis.window };
  t.after(() => {
    for (const [key, value] of Object.entries(previous)) {
      if (value === undefined) delete globalThis[key]; else globalThis[key] = value;
    }
  });
  globalThis.document = { getElementById: id => elements[id] };
  globalThis.window = { localStorage: { getItem: storage } };
  return elements;
}
const pages = ['popup.html', 'settings.html'];
function diagnosticFixture(t, page) {
  const el = setup(t, page, () => null);
  const calls = [];
  const runtime = { id:'kfncngcfohmfhebnnpfickijiefheieb', sendNativeMessage(host, request, callback) {
    calls.push({host, request, callback});
  } };
  globalThis.chrome = { runtime };
  return { el, calls, runtime };
}
const loadDiagnostics = () => import(new URL('ui/diagnostics.js?ui=' + instance++, root));
const loadSummary = () => import(new URL('ui/settings.js?ui=' + instance++, root));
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
    await loadDiagnostics();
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
    assert.match(el['probe-detail'].textContent, /Gemini \/ Polter CLI 未接入/);
  });

  test(page + ' diagnostic host failure and invalid status recover the button', async t => {
    const { el, calls, runtime } = diagnosticFixture(t, page);
    await loadDiagnostics();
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
    await loadDiagnostics();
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

  test(page + ' saved metadata snapshot distinguishes valid count, empty, malformed and read exception', async t => {
    let raw = null;
    let readFailure = false;
    let reads = 0;
    const el = setup(t, page, key => {
      assert.equal(key, 'polter.manual.metadata.v1');
      reads++;
      if (readFailure) throw new Error('private storage detail');
      return raw;
    });
    const count = () => el['saved-sessions'].textContent;
    await loadSummary();
    assert.equal(count(), '打开时快照：没有已保存的人工记录');
    const fields = { service:'gemini-web', cliTarget:'codex', worker:'A', task:'3626',
      intent:'审核', session:'session-A', request:'request-A' };
    const first = workspaceDraft([], fields, 100);
    const second = workspaceDraft([first], { ...fields, worker:'B', session:'session-B', request:'request-B' }, 101);
    raw = encodeWorkspace([first, second]);
    // No polling or inferred live counts: reopening is the explicit refresh.
    await settle();
    assert.equal(reads, 1);
    assert.equal(count(), '打开时快照：没有已保存的人工记录');
    await loadSummary();
    assert.equal(count(), '打开时快照：已保存 2 条人工元数据（恢复为归档）');
    const valid = raw;
    raw = '{broken';
    await loadSummary();
    assert.equal(count(), '打开时快照：无法读取已保存的人工元数据');
    raw = valid;
    readFailure = true;
    await loadSummary();
    assert.equal(count(), '打开时快照：无法读取已保存的人工元数据');
    assert.equal(reads, 4);
  });
}
