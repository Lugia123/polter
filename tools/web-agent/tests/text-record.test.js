import test from 'node:test';
import assert from 'node:assert/strict';
import { recordDraft, recordOutcome, CLI_TARGETS, SERVICE_IDS } from '../../../plugins/web-agent/chrome-extension/src/text-record.js';
import { MAX_TEXT, MAX_RECORDS } from '../../../plugins/web-agent/chrome-extension/src/manual.js';

const id = { service: 'gemini-web', cliTarget: 'codex', worker: 'A', task: '3614', intent: '审核', session: 's-A', request: 'r-A' };
const draft = (fields = {}, records = []) => recordDraft(records, { ...id, text: '审核说明\n普通文本', ...fields }, 10);
const result = (records, fields = {}) => recordOutcome(records, { ...id, phase: 'complete', text: '本地测试回答', ...fields }, 20);

test('text contract metadata only, deterministic and no mutation', () => {
  const records = draft();
  assert.deepEqual(records, draft());
  Object.freeze(records[0]);
  Object.freeze(records);
  const completed = result(records);
  assert.equal(records[0].phase, 'draft');
  assert.deepEqual(completed, [{ ...id, phase: 'complete', createdAt: 10, updatedAt: 20, reason: null }]);
  assert.doesNotMatch(JSON.stringify(completed), /审核说明|本地测试回答/);
  assert.deepEqual(SERVICE_IDS, ['gemini-web']);
  assert.deepEqual(CLI_TARGETS, ['claude-code', 'codex', 'opencode']);
  for (const cliTarget of CLI_TARGETS) {
    const fields = { cliTarget, intent: '设计' };
    assert.equal(result(draft(fields), fields)[0].cliTarget, cliTarget);
  }
});

test('text contract mismatch never alters another record', () => {
  const other = { ...id, worker: 'B', session: 's-B', request: 'r-B', cliTarget: 'claude-code' };
  const records = draft(other, draft());
  for (const fields of [{ worker: 'B' }, { session: 's-B' }, { request: 'r-B' }, { cliTarget: 'opencode' }, { task: '3615' }, { intent: '设计' }]) {
    assert.throws(() => result(records, fields), /identity mismatch/);
  }
  const completed = recordOutcome(records, { ...other, phase: 'complete', text: 'B' }, 20);
  assert.deepEqual(completed[0], records[0]);
  assert.equal(completed[1].phase, 'complete');
  assert.throws(() => result(records, { service: 'other-web' }), /unknown service/);
});

test('text contract duplicate and record limit', () => {
  assert.throws(() => draft({ worker: 'B' }, draft()), /duplicate request/);
  let records = [];
  for (let i = 0; i < MAX_RECORDS; i++) records = draft({ request: 'r-' + i }, records);
  assert.throws(() => draft({}, records), /record limit/);
});

test('text contract rejects unknown executable or hidden fields', () => {
  for (const fields of [{ tool: 'shell' }, { command: 'anything' }, { instructions: 'hidden' }, { other: 1 }, { execute: () => {} }, { url: 'https://example.invalid' }]) {
    assert.throws(() => draft(fields), /invalid fields/);
    assert.throws(() => result(draft(), fields), /invalid fields/);
  }
  const input = { ...id, text: 'hello' };
  Object.defineProperty(input, 'hidden', { value: 'hidden' });
  assert.throws(() => recordDraft([], input, 10), /invalid fields/);
  const accessor = { ...id };
  Object.defineProperty(accessor, 'text', { enumerable: true, get() { assert.fail('getter invoked'); } });
  assert.throws(() => recordDraft([], accessor, 10), /invalid fields/);
  assert.throws(() => draft({ cliTarget: 'shell' }), /unknown CLI target/);
  assert.throws(() => draft({ service: 'other-web' }), /unknown service/);
});

test('text contract valid and invalid body boundary reused from P2', () => {
  for (const text of ['', '  ', null, {}, ['a'], 'a\x00b', 'a\u202eb', 'x'.repeat(MAX_TEXT + 1)]) {
    assert.throws(() => draft({ text }), /正文/);
    assert.throws(() => result(draft(), { text }), /正文/);
  }
  assert.equal(draft({ text: 'x'.repeat(MAX_TEXT) })[0].phase, 'draft');
  assert.equal(result(draft(), { text: '设计：文本\n第二行' })[0].phase, 'complete');
});

test('text contract cancellation failure terminal and time order', () => {
  for (const fields of [{ phase: 'cancelled' }, { phase: 'failed', reason: 'unavailable' }]) {
    const records = recordOutcome(draft(), { ...id, ...fields }, 20);
    assert.equal(records[0].phase, fields.phase);
    assert.equal(records[0].reason, fields.reason ?? null);
    assert.throws(() => result(records), /invalid transition/);
    assert.throws(() => recordOutcome(records, { ...id, ...fields }, 30), /invalid transition/);
  }
  assert.throws(() => recordOutcome(draft(), { ...id, phase: 'failed', reason: 'arbitrary text' }, 20), /invalid reason/);
  assert.throws(() => recordOutcome(draft(), { ...id, phase: 'cancelled' }, 9), /invalid transition/);
  assert.throws(() => recordDraft([], { ...id, text: 'hello' }, NaN), /invalid time/);
  assert.throws(() => result(result(draft())), /invalid transition/);
});

test('text contract rejects malformed prior metadata instead of propagating it', () => {
  const records = draft();
  assert.throws(() => result([{ ...records[0], hidden: 'x' }]), /invalid fields/);
  assert.throws(() => result([records[0], records[0]]), /duplicate request/);
  assert.throws(() => result([{ ...records[0], reason: 'other' }]), /invalid reason/);
  assert.throws(() => result(Object.assign([...records], { hidden: 'something' })), /invalid record list/);
});

import { workspaceDraft, workspaceImport, workspaceHandoff, workspaceAnswer, workspaceTransition,
  encodeWorkspace, decodeWorkspace, exchange, serializeExchange, parseExchange, TTL } from '../../../plugins/web-agent/chrome-extension/src/text-record.js';

test('workspace exchange exact canonical round trip, original text and provenance', () => {
  const q = '原文\r\n"answer": <b>\\\nPOLTER TEXT 1\n尾部  ';
  const a = '回答\r\n"question": 🐾';
  const record = workspaceHandoff(workspaceDraft([], id, 100), q, true, 101);
  const handoff = exchange(record, 'handoff');
  const value = { ...handoff, kind: 'result', answer: a };
  for (const format of ['text', 'json']) {
    const raw = serializeExchange(value, format);
    assert.deepEqual(parseExchange(raw), value);
    if (format === 'text') assert.deepEqual(parseExchange(raw.replaceAll('\n', '\r\n')), value);
    assert.equal(serializeExchange(parseExchange(raw), format), raw);
    assert.equal(workspaceAnswer(record, parseExchange(raw), true, 102).answer, a);
    const imported = workspaceImport([], serializeExchange(handoff, format), 102);
    assert.equal(imported.question, q);
    assert.equal(imported.phase, 'draft');
    assert.throws(() => workspaceAnswer(imported, value, true, 103), /状态/);
  }
  assert.throws(() => parseExchange(JSON.stringify({ ...value, tool: 'no' })), /fields/);
  assert.throws(() => parseExchange(JSON.stringify(value).replace('"version":1', '"version":2,"version":1')), /duplicate/);
  assert.throws(() => parseExchange(JSON.stringify({ ...value, source: 'model' })), /source/);
  assert.throws(() => parseExchange('x'.repeat(400001)), /limit/);
});

test('workspace request mismatch, expiry, cancellation, error, recovery and metadata', () => {
  const r = workspaceHandoff(workspaceDraft([], id, 100), '原文', true, 101);
  const value = { ...exchange(r, 'handoff'), kind: 'result', answer: '回答' };
  for (const fields of [{ worker: 'B' }, { task: '2' }, { session: 'B' }, { request: 'B' },
    { cliTarget: 'opencode' }, { intent: '设计' }, { question: '不同文本' }, { createdAt: 101, expiresAt: 101 + TTL }]) {
    assert.throws(() => workspaceAnswer(r, { ...value, ...fields }, true, 102), /不匹配/);
  }
  assert.throws(() => workspaceAnswer(r, { ...value, createdAt: 101 }, true, 102), /expiry/);
  assert.throws(() => workspaceAnswer(r, { ...value, expiresAt: 101 + TTL }, true, 102), /expiry/);
  assert.throws(() => workspaceHandoff(workspaceDraft([], id, 100), '原文', true, 100 + TTL), /过期/);
  assert.throws(() => workspaceAnswer(r, value, false, 102), /确认/);
  assert.throws(() => workspaceAnswer(r, value, true, 100 + TTL), /过期/);
  assert.throws(() => workspaceImport([r], serializeExchange(exchange(r, 'handoff')), 102), /重复/);
  const done = workspaceAnswer(r, value, true, 102);
  assert.throws(() => workspaceAnswer(done, value, true, 103), /状态/);
  for (const action of ['cancelled', 'failed', 'expired']) {
    const terminal = workspaceTransition(r, action, true, 100 + TTL);
    assert.equal(terminal.question, undefined);
    assert.throws(() => workspaceAnswer(terminal, value, true, 103), /状态/);
    const next = workspaceTransition(terminal, 'draft', true, 100 + TTL, 'fresh', [terminal]);
    const handed = workspaceHandoff(next, '原文', true, 101 + TTL);
    assert.throws(() => workspaceAnswer(handed, value, true, 102 + TTL), /不匹配/);
  }
  const raw = encodeWorkspace([done]);
  assert.doesNotMatch(raw, /原文|回答/);
  const [restored] = decodeWorkspace(raw);
  assert.equal(restored.phase, 'archived');
  assert.throws(() => workspaceAnswer(restored, value, true, 103), /状态/);
});

test('workspace recovery rejects a request already owned by another record without mutation', () => {
  const a = workspaceTransition(workspaceDraft([], id, 100), 'cancelled', true, 101);
  const b = workspaceDraft([a], { ...id, worker: 'B', session: 's-B', request: 'r-B' }, 102);
  const records = Object.freeze([Object.freeze(a), Object.freeze(b)]);
  const before = JSON.stringify(records);
  assert.throws(() => workspaceTransition(a, 'draft', true, 103, b.request, records), /重复请求/);
  assert.equal(JSON.stringify(records), before);
  assert.throws(() => workspaceTransition(a, 'draft', true, 103, 'fresh'), /当前工作区/);
  const recovered = workspaceTransition(a, 'draft', true, 103, 'fresh', records);
  assert.equal(recovered.phase, 'draft');
  assert.equal(recovered.request, 'fresh');
  assert.equal(JSON.stringify(records), before);
});
