import test from 'node:test';
import assert from 'node:assert/strict';

import {
  HEADER_KIND,
  buildHeaderViewModel,
  formatExpiresAt,
} from '../../../plugins/web-agent/chrome-extension/src/header-view.js';
import {
  STATUS,
  applyAction,
  createInitialState,
  getBinding,
} from '../../../plugins/web-agent/chrome-extension/src/model.js';

const NOW = 1_700_000_000_000;

function confirmed(extra = {}) {
  return { now: NOW, confirmed: true, ...extra };
}

test('只有已确认显示、已关联且未过期的绑定才有状态头视图', () => {
  let state = createInitialState({ now: NOW });

  assert.equal(buildHeaderViewModel(getBinding(state, 'A'), { now: NOW }), null);
  assert.equal(buildHeaderViewModel(getBinding(state, 'B'), { now: NOW }), null);

  state = applyAction(state, 'B', 'show_header', confirmed()).state;
  const view = buildHeaderViewModel(getBinding(state, 'B'), { now: NOW });
  assert.ok(view);
  assert.equal(view.kind, HEADER_KIND);
  assert.equal(view.title, 'Polter 本地合成状态头');
  assert.match(view.notice, /不是真实网站/);
  assert.equal(view.workerId, 'B');
  assert.equal(view.taskAlias, 'T-SYNTH-B');
  assert.equal(view.cliSessionAlias, 'codex-sim-b');
  assert.equal(view.status, STATUS.LINKED);
  assert.equal(view.statusLabel, '已关联');
  assert.deepEqual(view.actions, []);
});

test('状态头视图会随排队/忙更新状态词，但不提供动作', () => {
  let state = createInitialState({ now: NOW });
  state = applyAction(state, 'B', 'show_header', confirmed()).state;
  state = applyAction(state, 'B', 'set_status', confirmed({ status: STATUS.QUEUED })).state;
  assert.equal(buildHeaderViewModel(getBinding(state, 'B'), { now: NOW }).statusLabel, '排队');

  state = applyAction(state, 'B', 'set_status', confirmed({ status: STATUS.BUSY })).state;
  const view = buildHeaderViewModel(getBinding(state, 'B'), { now: NOW });
  assert.equal(view.statusLabel, '忙');
  assert.deepEqual(view.actions, []);
});

test('断连、过期或状态不一致时不渲染状态头', () => {
  let state = createInitialState({ now: NOW });
  state = applyAction(state, 'B', 'show_header', confirmed()).state;
  state = applyAction(state, 'B', 'disconnect', confirmed()).state;
  assert.equal(buildHeaderViewModel(getBinding(state, 'B'), { now: NOW }), null);

  const inconsistent = {
    ...getBinding(state, 'B'),
    headerVisible: true,
  };
  assert.equal(buildHeaderViewModel(inconsistent, { now: NOW }), null);

  let expiredState = createInitialState({ now: NOW });
  expiredState = applyAction(expiredState, 'B', 'show_header', confirmed()).state;
  expiredState = applyAction(expiredState, 'B', 'simulate_expiry', confirmed()).state;
  assert.equal(buildHeaderViewModel(getBinding(expiredState, 'B'), { now: NOW }), null);
});

test('到期时间格式化对非法值返回未知', () => {
  assert.notEqual(formatExpiresAt(NOW + 60_000), '未知');
  assert.equal(formatExpiresAt(Number.NaN), '未知');
  assert.equal(formatExpiresAt(undefined), '未知');
  assert.equal(formatExpiresAt(Infinity), '未知');
});
