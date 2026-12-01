import test from 'node:test';
import assert from 'node:assert/strict';

import { applyAction, createInitialState } from '../../../plugins/web-agent/chrome-extension/src/model.js';
import {
  WORKER_SELECTION,
  buildTestPageView,
  resolveWorkerSelection,
} from '../../../plugins/web-agent/chrome-extension/src/test-page-model.js';

const NOW = 1_700_000_000_000;

function confirmed(extra = {}) {
  return { now: NOW, confirmed: true, ...extra };
}

function stateWithAHeader() {
  let state = createInitialState({ now: NOW });
  state = applyAction(state, 'A', 'verify_link', confirmed()).state;
  state = applyAction(state, 'A', 'show_header', confirmed()).state;
  return state;
}

test('worker 参数只接受精确的 A/B，缺失或未知都不回退', () => {
  for (const raw of [null, undefined, '']) {
    const result = resolveWorkerSelection(raw);
    assert.equal(result.ok, false);
    assert.equal(result.reason, WORKER_SELECTION.MISSING);
    assert.equal(result.workerId, null);
  }

  for (const raw of ['C', 'a', 'A ', ' B', 0, false]) {
    const result = resolveWorkerSelection(raw);
    assert.equal(result.ok, false, `不应接受 ${String(raw)}`);
    assert.equal(result.reason, WORKER_SELECTION.UNKNOWN);
    assert.equal(result.workerId, null);
  }

  assert.deepEqual(resolveWorkerSelection('A'), {
    ok: true,
    reason: null,
    requested: 'A',
    workerId: 'A',
  });
  assert.deepEqual(resolveWorkerSelection('B'), {
    ok: true,
    reason: null,
    requested: 'B',
    workerId: 'B',
  });
});

test('缺失 worker 参数时绝不显示 A 的已授权状态头', () => {
  const state = stateWithAHeader();
  for (const raw of [null, undefined, '']) {
    const view = buildTestPageView({ state, requestedWorker: raw, now: NOW });
    assert.equal(view.ok, false);
    assert.equal(view.workerId, null);
    assert.equal(view.binding, null);
    assert.equal(view.header, null);
    assert.match(view.notice, /未指定 worker/);
  }
});

test('未知 worker 参数时绝不显示 A 的已授权状态头', () => {
  const state = stateWithAHeader();
  for (const raw of ['C', 'a', 'A ']) {
    const view = buildTestPageView({ state, requestedWorker: raw, now: NOW });
    assert.equal(view.ok, false);
    assert.equal(view.workerId, null);
    assert.equal(view.binding, null);
    assert.equal(view.header, null);
    assert.match(view.notice, /未知 worker 参数/);
  }
});

test('有效 worker 参数精确选择对应绑定：A 可见，B 未显示', () => {
  const state = stateWithAHeader();

  const viewA = buildTestPageView({ state, requestedWorker: 'A', now: NOW });
  assert.equal(viewA.ok, true);
  assert.equal(viewA.workerId, 'A');
  assert.equal(viewA.binding.workerId, 'A');
  assert.equal(viewA.header.workerId, 'A');
  assert.equal(viewA.header.statusLabel, '已关联');

  const viewB = buildTestPageView({ state, requestedWorker: 'B', now: NOW });
  assert.equal(viewB.ok, true);
  assert.equal(viewB.workerId, 'B');
  assert.equal(viewB.binding.workerId, 'B');
  assert.equal(viewB.header, null, 'B 没有 headerVisible，不能借用 A 的状态头');
});

test('有效 worker 但绑定缺失时也不渲染状态头', () => {
  const state = stateWithAHeader();
  const withoutB = { ...state, bindings: { A: state.bindings.A } };

  const view = buildTestPageView({ state: withoutB, requestedWorker: 'B', now: NOW });
  assert.equal(view.ok, false);
  assert.equal(view.workerId, 'B');
  assert.equal(view.binding, null);
  assert.equal(view.header, null);
  assert.match(view.notice, /没有找到 Worker B/);
});
