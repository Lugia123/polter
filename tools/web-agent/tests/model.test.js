import test from 'node:test';
import assert from 'node:assert/strict';

import {
  DISCONNECT_REASON,
  ERROR,
  STATUS,
  applyAction,
  applyExpiry,
  createInitialState,
  describeActions,
  describeStatus,
  getBinding,
  isExpired,
} from '../../../plugins/web-agent/chrome-extension/src/model.js';

const NOW = 1_700_000_000_000;
const confirmed = (extra = {}) => ({ now: NOW, confirmed: true, ...extra });

function expectOk(result) {
  assert.equal(result.ok, true, `期望成功，实际错误：${result.error}`);
  return result;
}

function expectError(result, error) {
  assert.equal(result.ok, false, '期望失败，实际成功');
  assert.equal(result.error, error);
}

test('初始状态：A 待核对、B 已关联，两者独立且共享本地 TTL', () => {
  const state = createInitialState({ now: NOW });
  const a = getBinding(state, 'A');
  const b = getBinding(state, 'B');

  assert.equal(a.status, STATUS.PENDING_VERIFY);
  assert.equal(a.associated, false);
  assert.equal(a.headerVisible, false);
  assert.equal(b.status, STATUS.LINKED);
  assert.equal(b.associated, true);
  assert.equal(b.headerVisible, false);
  assert.ok(a.expiresAt > NOW);
  assert.ok(b.expiresAt > NOW);
  assert.notEqual(a.expiresAt, undefined);
});

test('A/B 隔离：修改 A 不改变 B', () => {
  const initial = createInitialState({ now: NOW });
  const bBefore = structuredClone(getBinding(initial, 'B'));

  const linkedA = expectOk(applyAction(initial, 'A', 'verify_link', confirmed())).state;
  expectOk(applyAction(linkedA, 'A', 'show_header', confirmed()));
  const busyA = expectOk(
    applyAction(linkedA, 'A', 'set_status', confirmed({ status: STATUS.BUSY })),
  ).state;

  assert.equal(getBinding(initial, 'A').status, STATUS.PENDING_VERIFY, '入参不能被修改');
  assert.equal(getBinding(linkedA, 'A').status, STATUS.LINKED);
  assert.equal(getBinding(busyA, 'B').status, STATUS.LINKED);
  assert.deepEqual(getBinding(busyA, 'B'), bBefore);
});

test('所有用户动作在未勾选确认时都被拒绝，且状态不变', () => {
  const initial = createInitialState({ now: NOW });

  expectError(applyAction(initial, 'A', 'verify_link', { now: NOW }), ERROR.CONFIRMATION_REQUIRED);
  expectError(applyAction(initial, 'B', 'set_status', { now: NOW, status: STATUS.BUSY }), ERROR.CONFIRMATION_REQUIRED);
  expectError(applyAction(initial, 'B', 'disconnect', { now: NOW }), ERROR.CONFIRMATION_REQUIRED);
  expectError(applyAction(initial, 'B', 'unbind', { now: NOW }), ERROR.CONFIRMATION_REQUIRED);
  expectError(applyAction(initial, 'B', 'show_header', { now: NOW }), ERROR.CONFIRMATION_REQUIRED);
  expectError(applyAction(initial, 'B', 'hide_header', { now: NOW }), ERROR.CONFIRMATION_REQUIRED);
  expectError(applyAction(initial, 'B', 'simulate_expiry', { now: NOW }), ERROR.CONFIRMATION_REQUIRED);

  const disconnected = expectOk(
    applyAction(initial, 'B', 'disconnect', confirmed()),
  ).state;
  expectError(
    applyAction(disconnected, 'B', 'recheck', { now: NOW }),
    ERROR.CONFIRMATION_REQUIRED,
  );
});

test('状态机：已关联、排队、忙之间只能按允许的方向切换', () => {
  let state = createInitialState({ now: NOW });

  state = expectOk(
    applyAction(state, 'B', 'set_status', confirmed({ status: STATUS.BUSY })),
  ).state;
  assert.equal(getBinding(state, 'B').status, STATUS.BUSY);

  state = expectOk(
    applyAction(state, 'B', 'set_status', confirmed({ status: STATUS.QUEUED })),
  ).state;
  assert.equal(getBinding(state, 'B').status, STATUS.QUEUED);

  state = expectOk(
    applyAction(state, 'B', 'set_status', confirmed({ status: STATUS.LINKED })),
  ).state;
  assert.equal(getBinding(state, 'B').status, STATUS.LINKED);

  expectError(
    applyAction(state, 'A', 'set_status', confirmed({ status: STATUS.BUSY })),
    ERROR.ILLEGAL_TRANSITION,
  );
  expectError(
    applyAction(state, 'B', 'set_status', confirmed({ status: STATUS.LINKED })),
    ERROR.ILLEGAL_TRANSITION,
  );
});

test('非法转换：待核对不能直接显示状态头，已关联不能再次核对', () => {
  const initial = createInitialState({ now: NOW });

  expectError(
    applyAction(initial, 'A', 'show_header', confirmed()),
    ERROR.NOT_ASSOCIATED,
  );
  expectError(
    applyAction(initial, 'B', 'verify_link', confirmed()),
    ERROR.ILLEGAL_TRANSITION,
  );
  expectError(
    applyAction(initial, 'B', 'recheck', confirmed()),
    ERROR.ILLEGAL_TRANSITION,
  );

  const linkedA = expectOk(applyAction(initial, 'A', 'verify_link', confirmed())).state;
  expectError(
    applyAction(linkedA, 'A', 'verify_link', confirmed()),
    ERROR.ILLEGAL_TRANSITION,
  );
});

test('显示/移除状态头都必须人工确认，且不能重复显示或移除', () => {
  let state = createInitialState({ now: NOW });

  expectError(applyAction(state, 'B', 'show_header', { now: NOW }), ERROR.CONFIRMATION_REQUIRED);
  state = expectOk(applyAction(state, 'B', 'show_header', confirmed())).state;
  assert.equal(getBinding(state, 'B').headerVisible, true);

  expectError(
    applyAction(state, 'B', 'show_header', confirmed()),
    ERROR.HEADER_ALREADY_VISIBLE,
  );
  expectError(applyAction(state, 'B', 'hide_header', { now: NOW }), ERROR.CONFIRMATION_REQUIRED);

  state = expectOk(applyAction(state, 'B', 'hide_header', confirmed())).state;
  assert.equal(getBinding(state, 'B').headerVisible, false);
  expectError(
    applyAction(state, 'B', 'hide_header', confirmed()),
    ERROR.HEADER_NOT_VISIBLE,
  );
});

test('断连保留绑定记录、移除状态头；解绑与断连是两种不同状态', () => {
  let state = createInitialState({ now: NOW });
  state = expectOk(applyAction(state, 'B', 'show_header', confirmed())).state;

  state = expectOk(applyAction(state, 'B', 'disconnect', confirmed())).state;
  let b = getBinding(state, 'B');
  assert.equal(b.status, STATUS.DISCONNECTED);
  assert.equal(b.associated, true);
  assert.equal(b.headerVisible, false);
  assert.equal(b.disconnectReason, DISCONNECT_REASON.LINK_LOST);
  assert.match(describeStatus(b, NOW), /连接断开/);
  expectError(
    applyAction(state, 'B', 'show_header', confirmed()),
    ERROR.ILLEGAL_TRANSITION,
  );

  state = expectOk(applyAction(state, 'B', 'recheck', confirmed())).state;
  assert.equal(getBinding(state, 'B').status, STATUS.PENDING_VERIFY);
  state = expectOk(applyAction(state, 'B', 'verify_link', confirmed())).state;
  state = expectOk(applyAction(state, 'B', 'show_header', confirmed())).state;
  assert.equal(getBinding(state, 'B').headerVisible, true);
  state = expectOk(applyAction(state, 'B', 'unbind', confirmed())).state;

  b = getBinding(state, 'B');
  assert.equal(b.status, STATUS.DISCONNECTED);
  assert.equal(b.associated, false);
  assert.equal(b.headerVisible, false);
  assert.equal(b.disconnectReason, DISCONNECT_REASON.UNBOUND);
  assert.match(describeStatus(b, NOW), /已解绑/);
  assert.doesNotMatch(describeStatus(b, NOW), /连接断开/);

  expectError(applyAction(state, 'B', 'unbind', confirmed()), ERROR.ILLEGAL_TRANSITION);
});

test('过期：状态头消失、动作被拒，重新核对后可以关联', () => {
  let state = createInitialState({ now: NOW });
  state = expectOk(applyAction(state, 'B', 'show_header', confirmed())).state;
  state = expectOk(applyAction(state, 'B', 'simulate_expiry', confirmed())).state;

  let b = getBinding(state, 'B');
  assert.equal(b.expired, true);
  assert.equal(b.status, STATUS.DISCONNECTED);
  assert.equal(b.associated, false);
  assert.equal(b.headerVisible, false);
  assert.equal(b.disconnectReason, DISCONNECT_REASON.EXPIRED);
  assert.match(describeStatus(b, NOW), /已过期/);

  expectError(applyAction(state, 'B', 'show_header', confirmed()), ERROR.EXPIRED);
  expectError(
    applyAction(state, 'B', 'set_status', confirmed({ status: STATUS.BUSY })),
    ERROR.EXPIRED,
  );

  state = expectOk(applyAction(state, 'B', 'recheck', confirmed())).state;
  b = getBinding(state, 'B');
  assert.equal(b.status, STATUS.PENDING_VERIFY);
  assert.equal(b.expired, false);
  assert.equal(b.associated, false);
  assert.ok(b.expiresAt > NOW);

  state = expectOk(applyAction(state, 'B', 'verify_link', confirmed())).state;
  assert.equal(getBinding(state, 'B').status, STATUS.LINKED);
  state = expectOk(applyAction(state, 'B', 'show_header', confirmed())).state;
  assert.equal(getBinding(state, 'B').headerVisible, true);
});

test('applyExpiry 自动处理超时，不修改其它 worker，也不修改入参', () => {
  let state = createInitialState({ now: NOW, ttlMs: 10_000 });
  state = expectOk(applyAction(state, 'A', 'verify_link', confirmed())).state;
  state = expectOk(applyAction(state, 'A', 'show_header', confirmed())).state;
  assert.equal(getBinding(state, 'A').headerVisible, true);

  const withNearExpiry = {
    ...state,
    bindings: {
      ...state.bindings,
      A: { ...state.bindings.A, expiresAt: NOW + 10 },
      B: { ...state.bindings.B, expiresAt: NOW + 100_000 },
    },
  };
  const bBefore = structuredClone(withNearExpiry.bindings.B);

  const expired = applyExpiry(withNearExpiry, { now: NOW + 20 });
  const a = getBinding(expired, 'A');
  assert.equal(a.status, STATUS.DISCONNECTED);
  assert.equal(a.expired, true);
  assert.equal(a.associated, false);
  assert.equal(a.headerVisible, false);
  assert.equal(a.disconnectReason, DISCONNECT_REASON.EXPIRED);
  assert.deepEqual(getBinding(expired, 'B'), bBefore);
  assert.equal(withNearExpiry.bindings.A.expired, false, '入参不能被修改');

  assert.equal(applyExpiry(expired, { now: NOW + 30 }), expired);
  assert.equal(isExpired(a, NOW + 20), true);
  assert.equal(isExpired(getBinding(expired, 'B'), NOW + 20), false);
});

test('未知 worker、未知动作、未知目标状态都被拒绝', () => {
  const state = createInitialState({ now: NOW });

  expectError(applyAction(state, 'C', 'verify_link', confirmed()), ERROR.UNKNOWN_WORKER);
  expectError(applyAction(state, 'B', 'launch_cli', confirmed()), ERROR.UNKNOWN_ACTION);
  expectError(
    applyAction(state, 'B', 'set_status', confirmed({ status: 'unknown' })),
    ERROR.ILLEGAL_TRANSITION,
  );
});

test('describeActions 只给可信扩展 UI 提供动作，且跟随状态变化', () => {
  let state = createInitialState({ now: NOW });
  const aActions = describeActions(getBinding(state, 'A'), NOW).map((item) => item.action);
  assert.deepEqual(aActions, ['verify_link', 'unbind']);

  const bActions = describeActions(getBinding(state, 'B'), NOW);
  assert.ok(bActions.some((item) => item.action === 'show_header'));
  assert.ok(bActions.some((item) => item.action === 'disconnect'));
  assert.ok(bActions.every((item) => item.action !== 'hide_header'));

  state = expectOk(applyAction(state, 'B', 'show_header', confirmed())).state;
  const visibleActions = describeActions(getBinding(state, 'B'), NOW);
  assert.ok(visibleActions.some((item) => item.action === 'hide_header'));
  assert.ok(visibleActions.every((item) => item.action !== 'show_header'));

  state = expectOk(applyAction(state, 'B', 'disconnect', confirmed())).state;
  assert.deepEqual(
    describeActions(getBinding(state, 'B'), NOW).map((item) => item.action),
    ['recheck'],
  );
});
