import test from 'node:test';
import assert from 'node:assert/strict';

import {
  CODEC_WARNING,
  STORAGE_VERSION,
  decodeState,
  encodeState,
} from '../../../plugins/web-agent/chrome-extension/src/codec.js';
import {
  STATUS,
  applyAction,
  createInitialState,
  getBinding,
} from '../../../plugins/web-agent/chrome-extension/src/model.js';

const NOW = 1_700_000_000_000;

function sampleState() {
  let state = createInitialState({ now: NOW });
  state = applyAction(state, 'A', 'verify_link', { now: NOW, confirmed: true }).state;
  state = applyAction(state, 'A', 'show_header', { now: NOW, confirmed: true }).state;
  state = applyAction(state, 'B', 'simulate_expiry', { now: NOW, confirmed: true }).state;
  return state;
}

function withDecodedMutation(mutator) {
  const raw = JSON.parse(encodeState(createInitialState({ now: NOW })));
  mutator(raw);
  return JSON.stringify(raw);
}

test('编码再解码保留 A/B 状态、状态头与过期字段', () => {
  const state = sampleState();
  const decoded = decodeState(encodeState(state), { now: NOW });

  assert.equal(decoded.recovered, false);
  assert.equal(decoded.warning, null);
  assert.equal(decoded.state.version, STORAGE_VERSION);
  assert.equal(getBinding(decoded.state, 'A').status, STATUS.LINKED);
  assert.equal(getBinding(decoded.state, 'A').headerVisible, true);
  assert.equal(getBinding(decoded.state, 'B').expired, true);
  assert.equal(getBinding(decoded.state, 'B').status, STATUS.DISCONNECTED);
});

test('编码只保留白名单字段，不带入其它内容', () => {
  const state = createInitialState({ now: NOW });
  state.bindings.A.secret = '不应被保存';
  state.bindings.A.manualText = '合成文本也不应被保存';

  const encoded = encodeState(state);
  assert.equal(encoded.includes('不应被保存'), false);
  assert.equal(encoded.includes('合成文本也不应被保存'), false);

  const parsed = JSON.parse(encoded);
  assert.deepEqual(Object.keys(parsed.bindings.A).sort(), [
    'associated',
    'cliSessionAlias',
    'disconnectReason',
    'expired',
    'expiresAt',
    'headerVisible',
    'label',
    'revision',
    'status',
    'taskAlias',
    'workerId',
  ]);
});

test('空存储按初始状态处理，不报损坏', () => {
  for (const raw of [null, undefined, '']) {
    const decoded = decodeState(raw, { now: NOW });
    assert.equal(decoded.recovered, false);
    assert.equal(decoded.warning, null);
    assert.equal(getBinding(decoded.state, 'A').status, STATUS.PENDING_VERIFY);
    assert.equal(getBinding(decoded.state, 'B').status, STATUS.LINKED);
  }
});

test('损坏 JSON、错误版本、非法字段和缺失 worker 都回退到初始状态', () => {
  const cases = [
    ['不是 JSON', CODEC_WARNING.INVALID_JSON],
    [JSON.stringify({ version: 99, bindings: {} }), CODEC_WARNING.INVALID_VERSION],
    [
      withDecodedMutation((raw) => {
        raw.bindings.A.status = 'launch_cli';
      }),
      CODEC_WARNING.INVALID_BINDING,
    ],
    [
      withDecodedMutation((raw) => {
        delete raw.bindings.B;
      }),
      CODEC_WARNING.INVALID_BINDING,
    ],
    [
      withDecodedMutation((raw) => {
        raw.bindings.C = raw.bindings.A;
      }),
      CODEC_WARNING.INVALID_BINDING,
    ],
    [
      withDecodedMutation((raw) => {
        raw.bindings.A.expiresAt = 'later';
      }),
      CODEC_WARNING.INVALID_BINDING,
    ],
  ];

  for (const [raw, warning] of cases) {
    const decoded = decodeState(raw, { now: NOW });
    assert.equal(decoded.recovered, true, `应回退：${raw}`);
    assert.equal(decoded.warning, warning);
    assert.equal(getBinding(decoded.state, 'A').status, STATUS.PENDING_VERIFY);
    assert.equal(getBinding(decoded.state, 'B').status, STATUS.LINKED);
  }
});

test('回退产生的初始状态彼此独立，不共享引用', () => {
  const first = decodeState('不是 JSON', { now: NOW }).state;
  const second = decodeState('也不是 JSON', { now: NOW }).state;
  first.bindings.A.status = STATUS.BUSY;
  assert.equal(getBinding(second, 'A').status, STATUS.PENDING_VERIFY);
});
