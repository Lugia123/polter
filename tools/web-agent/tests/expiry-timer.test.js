import test from 'node:test';
import assert from 'node:assert/strict';

import { createExpiryTimer } from '../../../plugins/web-agent/chrome-extension/src/expiry-timer.js';
import {
  STATUS,
  applyAction,
  applyExpiry,
  createInitialState,
} from '../../../plugins/web-agent/chrome-extension/src/model.js';
import { buildTestPageView } from '../../../plugins/web-agent/chrome-extension/src/test-page-model.js';

const NOW = 1_700_000_000_000;

function makeHarness(initialNow = NOW) {
  let now = initialNow;
  let nextId = 1;
  const timers = new Map();
  const scheduled = [];
  const cleared = [];
  let fired = 0;

  const timer = createExpiryTimer({
    now: () => now,
    setTimeoutFn: (fn, delay) => {
      const handle = nextId;
      nextId += 1;
      timers.set(handle, fn);
      scheduled.push({ handle, delay });
      return handle;
    },
    clearTimeoutFn: (handle) => {
      cleared.push(handle);
      timers.delete(handle);
    },
    onExpire: () => {
      fired += 1;
    },
  });

  return {
    timer,
    scheduled,
    cleared,
    get fired() {
      return fired;
    },
    get pending() {
      return timers.size;
    },
    advance(ms) {
      now += ms;
    },
    fire() {
      const entries = [...timers.entries()];
      timers.clear();
      for (const [, fn] of entries) fn();
    },
  };
}

function stateWithAHeader() {
  let state = createInitialState({ now: NOW });
  state = applyAction(state, 'A', 'verify_link', { now: NOW, confirmed: true }).state;
  state = applyAction(state, 'A', 'show_header', { now: NOW, confirmed: true }).state;
  return state;
}

test('到期只在单次 setTimeout 触发一次，触发后不再活跃', () => {
  const harness = makeHarness();
  const delay = harness.timer.schedule(NOW + 5_000);

  assert.equal(delay, 5_001);
  assert.equal(harness.timer.active, true);
  assert.equal(harness.timer.scheduledAt, NOW + 5_000);
  assert.equal(harness.scheduled.length, 1);
  assert.equal(harness.pending, 1);

  harness.advance(5_000);
  harness.fire();
  assert.equal(harness.fired, 1);
  assert.equal(harness.timer.active, false);
  assert.equal(harness.timer.scheduledAt, null);
  assert.equal(harness.pending, 0);

  harness.fire();
  assert.equal(harness.fired, 1, '单次定时器不应再次触发');
});

test('重新调度会取消旧定时器，只保留一个', () => {
  const harness = makeHarness();
  harness.timer.schedule(NOW + 5_000);
  const firstHandle = harness.scheduled[0].handle;

  const delay = harness.timer.schedule(NOW + 9_000);
  assert.equal(delay, 9_001);
  assert.deepEqual(harness.cleared, [firstHandle]);
  assert.equal(harness.pending, 1);
  assert.equal(harness.scheduled.length, 2);
  assert.equal(harness.timer.scheduledAt, NOW + 9_000);
});

test('取消后不再触发回调', () => {
  const harness = makeHarness();
  harness.timer.schedule(NOW + 5_000);
  harness.timer.cancel();

  assert.equal(harness.timer.active, false);
  assert.equal(harness.pending, 0);
  harness.fire();
  assert.equal(harness.fired, 0);
});

test('无有效到期时间时不设置定时器', () => {
  const harness = makeHarness();
  assert.equal(harness.timer.schedule(Number.NaN), null);
  assert.equal(harness.timer.schedule(Infinity), null);
  assert.equal(harness.timer.active, false);
  assert.equal(harness.scheduled.length, 0);
});

test('已经过去的到期时间只在下一个 tick 触发', () => {
  const harness = makeHarness(NOW + 10_000);
  const delay = harness.timer.schedule(NOW);
  assert.equal(delay, 1);
  assert.equal(harness.timer.active, true);
});

test('已授权状态头在到期回调中失效，不依赖 storage 事件或聚焦', () => {
  let state = stateWithAHeader();
  let now = NOW;
  let lastView = null;
  let nextId = 1;
  const timers = new Map();

  const timer = createExpiryTimer({
    now: () => now,
    setTimeoutFn: (fn) => {
      const handle = nextId;
      nextId += 1;
      timers.set(handle, fn);
      return handle;
    },
    clearTimeoutFn: (handle) => timers.delete(handle),
    onExpire: () => {
      state = applyExpiry(state, { now });
      lastView = buildTestPageView({ state, requestedWorker: 'A', now });
    },
  });

  const expiresAt = state.bindings.A.expiresAt;
  timer.schedule(expiresAt);
  assert.equal(lastView, null);

  now = expiresAt;
  for (const [handle, fn] of [...timers.entries()]) {
    timers.delete(handle);
    fn();
  }

  assert.ok(lastView);
  assert.equal(lastView.header, null);
  assert.equal(lastView.binding.status, STATUS.DISCONNECTED);
  assert.equal(lastView.binding.expired, true);
  assert.equal(lastView.binding.headerVisible, false);
});
