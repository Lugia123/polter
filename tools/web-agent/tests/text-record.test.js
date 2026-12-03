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
