import test from 'node:test';
import assert from 'node:assert/strict';
import { create, handoff, answer, transition, handoffText, receipt, encode, decode, MAX_TEXT } from '../../../plugins/web-agent/chrome-extension/src/manual.js';
import { readManualMetadata, writeManualMetadata, deleteManualMetadata } from '../../../plugins/web-agent/chrome-extension/src/ui-store.js';
import { workspaceDraft, workspaceHandoff, workspaceAnswer, exchange, decodeWorkspace, workspaceTransition } from '../../../plugins/web-agent/chrome-extension/src/text-record.js';
const a = { worker: 'reviewer-甲', task: '3591', intent: '审核', session: 'review-1' };
const b = { worker: 'designer-乙', task: '3592', intent: '设计', session: 'design-2' };
const draft = () => create([], a);
const ready = () => handoff(draft(), '普通待审文本', true);

test('manual positive: independent user-created records, literal text and confirmed answer', () => {
  const x = draft();
  const y = create([x], b);
  const sent = handoff(x, '普通待审文本', true);
  assert.match(handoffText(sent), /reviewer-甲/);
  const complete = answer(sent, a, '<b>普通回答</b>', true);
  assert.match(receipt(complete), /<b>普通回答<\/b>/);
  assert.match(receipt(complete), /未验证模型身份/);
  assert.equal(y.phase, 'draft');
  assert.throws(() => receipt(y));
});
test('manual confirmations gate output', () => {
  assert.throws(() => handoff(draft(), '普通文字', false), /需要人工确认/);
  assert.throws(() => handoffText(draft()));
  assert.throws(() => answer(ready(), a, '普通文字', false));
  assert.throws(() => receipt(ready()));
});
test('manual mismatch rejects ordinary task and session', () => {
  for (const fields of [{ ...a, task: '3592' }, { ...a, session: 'review-2' }, { ...a, worker: b.worker }]) {
    assert.throws(() => answer(ready(), fields, '普通回答', true), /不匹配/);
  }
});
test('manual cancel archive resume strips text and requires reconfirmation', () => {
  const cancelled = transition(ready(), 'cancelled', true);
  assert.equal(cancelled.question, undefined);
  assert.throws(() => answer(cancelled, a, '普通回答', true));
  assert.throws(() => transition(cancelled, 'draft', false));
  const archived = transition(cancelled, 'archived', true);
  const restored = transition(archived, 'draft', true);
  assert.throws(() => handoffText(restored));
  assert.equal(handoff(restored, '新文字', true).phase, 'handoff');
});
test('manual save contains only metadata; restore does not replay prior answer', () => {
  const complete = answer(ready(), a, '普通回答', true);
  const text = encode([complete]);
  assert.equal(text.includes('普通'), false);
  const [restored] = decode(text);
  assert.equal(restored.phase, 'archived');
  assert.throws(() => receipt(restored));
  assert.deepEqual(decode(null), []);
  assert.throws(() => decode('[{}]'));
});
test('manual input and size limits reject invalid or duplicate data', () => {
  for (const patch of [{ task: '0' }, { worker: 'bad label' }, { intent: 'other' }, { session: '' }]) {
    assert.throws(() => create([], { ...a, ...patch }));
  }
  assert.throws(() => create([draft()], a));
  assert.throws(() => create(Array(20).fill(draft()), b));
  for (const text of ['', ' ', 'x'.repeat(MAX_TEXT + 1), 'x\x00']) assert.throws(() => handoff(draft(), text, true));
  assert.equal(handoff(draft(), 'x'.repeat(MAX_TEXT), true).question.length, MAX_TEXT);
});

test('manual explicit metadata storage never writes bodies and delete clears only manual key', () => {
  const storage = new Map([['polter.synthetic.bindings.v1', 'P1']]);
  globalThis.window = { localStorage: {
    getItem: key => storage.get(key) ?? null,
    setItem: (key, value) => storage.set(key, value),
    removeItem: key => storage.delete(key),
  } };
  try {
    const record = workspaceHandoff(workspaceDraft([], { ...a, service: 'gemini-web', cliTarget: 'codex', request: 'new-request' }, 100), '普通待审文本', true, 101);
    const complete = workspaceAnswer(record, { ...exchange(record, 'handoff'), kind: 'result', answer: '普通回答' }, true, 102);
    assert.equal(readManualMetadata(), null);
    writeManualMetadata([complete]);
    assert.equal(readManualMetadata().includes('普通'), false);
    assert.equal(JSON.parse(readManualMetadata()).version, 1);
    assert.equal(decodeWorkspace(readManualMetadata())[0].phase, 'archived');
    storage.set('polter.manual.metadata.v1', encode([answer(ready(), a, '普通回答', true)]));
    const legacy = decodeWorkspace(readManualMetadata());
    assert.equal(legacy[0].phase, 'archived');
    assert.equal(legacy[0].question, undefined);
    assert.equal(legacy[0].answer, undefined);
    const resumed = workspaceTransition(legacy[0], 'draft', true, 200, 'fresh-request', legacy);
    assert.notEqual(resumed.request, legacy[0].request);
    assert.throws(() => workspaceHandoff(resumed, '新文本', false, 201), /确认/);
    assert.throws(() => exchange(resumed, 'handoff'), /state/);
    deleteManualMetadata();
    assert.equal(readManualMetadata(), null);
    assert.equal(storage.get('polter.synthetic.bindings.v1'), 'P1');
  } finally { delete globalThis.window; }
});
