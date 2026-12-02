// A5 探针单位测试：Mock transport 覆盖白名单、四种状态、超时与全部负控。
// 被测对象是 src/probe.js；不启动 Chrome、不加载扩展、不发真实 Native Messaging。

import test from 'node:test';
import assert from 'node:assert/strict';

import {
  HOST_NAME,
  HOST_STATUS,
  PROBE_NOTICE,
  PROBE_STATE,
  PROBE_STATE_LABELS,
  PROTOCOL_VERSION,
  REQUEST_STATUS,
  REQUEST_VERSION,
  bindProbeButton,
  createChromeTransport,
  createProbeController,
  describeProbeResult,
  describeProbeStart,
  parseStatusResponse,
  parseVersionResponse,
  resolveFixedRequest,
  runProbe,
} from '../../../plugins/web-agent/chrome-extension/src/probe.js';

const VERSION_OK = Object.freeze({ protocol: PROTOCOL_VERSION, version: '0.1.0' });
const STATUS_OK = Object.freeze({
  protocol: PROTOCOL_VERSION,
  status: HOST_STATUS.NOT_CONNECTED,
});

/**
 * Mock transport：记录每条发出的消息，按顺序回放固定响应。
 * 响应可以是普通对象，也可以是 Error（模拟 host 缺失/断连）。
 */
function mockTransport(responses = [], { available = true } = {}) {
  const log = [];
  let index = 0;
  return {
    log,
    transport: {
      available,
      request(message) {
        log.push(message);
        const next = responses[index];
        index += 1;
        if (next instanceof Error) return Promise.reject(next);
        return Promise.resolve(next);
      },
    },
  };
}

/// 虚拟时钟：记录每次 schedule 的毫秒数，fireNext() 手动触发最早的一次。
function fakeClock() {
  let next = 1;
  const timers = new Map();
  const scheduled = [];
  const cleared = [];
  return {
    scheduled,
    cleared,
    setTimeoutFn(fn, ms) {
      const id = next;
      next += 1;
      timers.set(id, fn);
      scheduled.push({ id, ms });
      return id;
    },
    clearTimeoutFn(id) {
      cleared.push(id);
      timers.delete(id);
    },
    fireNext() {
      const first = timers.entries().next();
      if (first.done) return false;
      const [id, fn] = first.value;
      timers.delete(id);
      fn();
      return true;
    },
    get pending() {
      return timers.size;
    },
  };
}

/// 记录 sendNativeMessage 的 host/message；respond 返回 undefined 表示不回包。
function fakeChrome({ respond = null } = {}) {
  const calls = [];
  const callbacks = [];
  const runtime = {
    lastError: undefined,
    sendNativeMessage(host, message, callback) {
      calls.push({ host, message });
      callbacks.push(callback);
      if (respond) {
        const response = respond(message);
        if (response !== undefined) callback(response);
      }
    },
  };
  return { chromeApi: { runtime }, calls, callbacks };
}

test('ready：version 与 status 都合法时返回探针就绪，并只发固定两条请求', async () => {
  const { transport, log } = mockTransport([VERSION_OK, STATUS_OK]);

  const result = await runProbe(transport);

  assert.equal(result.state, PROBE_STATE.READY);
  assert.equal(result.label, '本机固定探针已应答');
  assert.equal(result.version, '0.1.0');
  assert.equal(result.hostStatus, 'not-connected');
  assert.deepEqual(log, [REQUEST_VERSION, REQUEST_STATUS]);
});

test('缺 host：transport 不可用时不发任何请求，返回未连接', async () => {
  const { transport, log } = mockTransport([VERSION_OK, STATUS_OK], { available: false });

  const result = await runProbe(transport);

  assert.equal(result.state, PROBE_STATE.NOT_CONNECTED);
  assert.equal(result.label, '本机探针未连接');
  assert.equal(result.reason, 'transport_unavailable');
  assert.equal(log.length, 0);
});

test('缺 host：请求被拒绝时返回未连接，且不再发 status', async () => {
  const { transport, log } = mockTransport([new Error('Specified native messaging host not found.')]);

  const result = await runProbe(transport);

  assert.equal(result.state, PROBE_STATE.NOT_CONNECTED);
  assert.equal(result.reason, 'host_not_connected');
  assert.equal(log.length, 1);
  assert.deepEqual(log[0], REQUEST_VERSION);
});

test('错误字段：version 响应多出字段时返回不可用，且不发 status', async () => {
  const { transport, log } = mockTransport([{ protocol: PROTOCOL_VERSION, version: '0.1.0', extra: true }]);

  const result = await runProbe(transport);

  assert.equal(result.state, PROBE_STATE.UNAVAILABLE);
  assert.equal(result.reason, 'unexpected_fields');
  assert.equal(log.length, 1);
});

test('错误字段：version 响应缺少 version 时返回不可用', async () => {
  const { transport } = mockTransport([{ protocol: PROTOCOL_VERSION }]);

  const result = await runProbe(transport);

  assert.equal(result.state, PROBE_STATE.UNAVAILABLE);
  assert.equal(result.reason, 'unexpected_fields');
});

test('错误字段：protocol 不是整数时返回不可用', async () => {
  const { transport } = mockTransport([{ protocol: '1', version: '0.1.0' }]);

  const result = await runProbe(transport);

  assert.equal(result.state, PROBE_STATE.UNAVAILABLE);
  assert.equal(result.reason, 'protocol_not_integer');
});

test('版本不兼容：protocol 不是 1 时返回版本不兼容，且不发 status', async () => {
  const { transport, log } = mockTransport([{ protocol: 2, version: '0.1.0' }]);

  const result = await runProbe(transport);

  assert.equal(result.state, PROBE_STATE.INCOMPATIBLE);
  assert.equal(result.label, '版本不兼容');
  assert.equal(result.reason, 'protocol_mismatch');
  assert.equal(log.length, 1);
});

test('错误字段：version 不是合法版本串时返回不可用', async () => {
  const { transport } = mockTransport([{ protocol: PROTOCOL_VERSION, version: 'not-a-version' }]);

  const result = await runProbe(transport);

  assert.equal(result.state, PROBE_STATE.UNAVAILABLE);
  assert.equal(result.reason, 'version_field_invalid');
});

test('未知组件版本：停止，不发送 status', async () => {
  const { transport, log } = mockTransport([{ protocol: PROTOCOL_VERSION, version: '9.9.9' }]);
  const result = await runProbe(transport);
  assert.equal(result.state, PROBE_STATE.INCOMPATIBLE);
  assert.equal(result.reason, 'component_version_mismatch');
  assert.equal(log.length, 1);
});

test('未知数据：status 响应值未知时返回不可用', async () => {
  const { transport } = mockTransport([VERSION_OK, { protocol: PROTOCOL_VERSION, status: 'connected' }]);

  const result = await runProbe(transport);

  assert.equal(result.state, PROBE_STATE.UNAVAILABLE);
  assert.equal(result.reason, 'unknown_status');
});

test('版本不兼容：status 响应 protocol 不符时返回版本不兼容', async () => {
  const { transport } = mockTransport([
    VERSION_OK,
    { protocol: PROTOCOL_VERSION + 1, status: HOST_STATUS.NOT_CONNECTED },
  ]);

  const result = await runProbe(transport);

  assert.equal(result.state, PROBE_STATE.INCOMPATIBLE);
  assert.equal(result.reason, 'protocol_mismatch');
});

test('未知数据：非对象响应（字符串/数组/null）一律不可用', async () => {
  for (const bad of ['not-an-object', [], null]) {
    const { transport } = mockTransport([bad]);
    const result = await runProbe(transport);
    assert.equal(result.state, PROBE_STATE.UNAVAILABLE, `响应 ${JSON.stringify(bad)} 应为不可用`);
    assert.equal(result.reason, 'response_not_object');
  }
});

test('固定请求：两条请求是冻结常量，runProbe 原样发送且不带其它键', async () => {
  assert.deepEqual(REQUEST_VERSION, { type: 'version' });
  assert.deepEqual(REQUEST_STATUS, { type: 'status' });
  assert.deepEqual(Object.keys(REQUEST_VERSION), ['type']);
  assert.deepEqual(Object.keys(REQUEST_STATUS), ['type']);
  assert.equal(Object.isFrozen(REQUEST_VERSION), true);
  assert.equal(Object.isFrozen(REQUEST_STATUS), true);

  const { transport, log } = mockTransport([VERSION_OK, STATUS_OK]);
  await runProbe(transport);

  assert.equal(log.length, 2);
  assert.equal(log[0], REQUEST_VERSION);
  assert.equal(log[1], REQUEST_STATUS);
});

test('白名单：resolveFixedRequest 只把精确的两条查询映射回冻结常量', () => {
  assert.equal(resolveFixedRequest({ type: 'version' }), REQUEST_VERSION);
  assert.equal(resolveFixedRequest({ type: 'status' }), REQUEST_STATUS);

  const rejected = [
    { type: 'version', extra: true },
    { type: 'status', nested: {} },
    { type: 'write' },
    { type: 'VERSION' },
    { type: ' version' },
    { type: 'status ' },
    { kind: 'version' },
    { type: 1 },
    {},
    null,
    undefined,
    [],
    ['version'],
    'version',
    42,
    () => 'version',
  ];
  for (const bad of rejected) {
    assert.equal(resolveFixedRequest(bad), null, `${String(bad)} 不在白名单内`);
  }
});

test('Chrome 边界：恶意/额外/未知输入直接拒绝，0 次 sendNativeMessage', async () => {
  const rejected = [
    { type: 'version', extra: true },
    { type: 'status', nested: {} },
    { type: 'write' },
    { type: 'VERSION' },
    { type: ' version' },
    { type: 1 },
    { kind: 'version' },
    {},
    null,
    undefined,
    [],
    'version',
    42,
  ];

  for (const bad of rejected) {
    const clock = fakeClock();
    const { chromeApi, calls } = fakeChrome({ respond: () => ({}) });
    const transport = createChromeTransport({
      chromeApi,
      setTimeoutFn: clock.setTimeoutFn,
      clearTimeoutFn: clock.clearTimeoutFn,
      timeoutMs: 50,
    });

    await assert.rejects(
      () => transport.request(bad),
      (error) => error.code === 'unknown_query' && error.message === 'unknown_query',
    );
    assert.equal(calls.length, 0, `不应转发输入：${String(bad)}`);
    assert.equal(clock.scheduled.length, 0, '白名单拒绝不应启动 timer');
  }
});

test('Chrome 边界：合法的外部副本也映射回冻结常量，不转发调用方对象', async () => {
  const external = { type: 'version' };
  const clock = fakeClock();
  const { chromeApi, calls } = fakeChrome({ respond: () => ({ protocol: PROTOCOL_VERSION }) });
  const transport = createChromeTransport({
    chromeApi,
    setTimeoutFn: clock.setTimeoutFn,
    clearTimeoutFn: clock.clearTimeoutFn,
    timeoutMs: 50,
  });

  const response = await transport.request(external);

  assert.deepEqual(response, { protocol: PROTOCOL_VERSION });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].host, HOST_NAME);
  assert.equal(calls[0].message, REQUEST_VERSION);
  assert.notEqual(calls[0].message, external);
  assert.equal(Object.isFrozen(calls[0].message), true);
});

test('lastError 归一化：不把原始 host 路径或错误文本带给上层', async () => {
  const rawError = 'Specified native messaging host not found: /Users/secret/host-manifest.json';
  const runtime = {
    lastError: { message: rawError },
    sendNativeMessage(_host, _message, callback) {
      callback(undefined);
    },
  };
  const clock = fakeClock();
  const transport = createChromeTransport({
    chromeApi: { runtime },
    setTimeoutFn: clock.setTimeoutFn,
    clearTimeoutFn: clock.clearTimeoutFn,
    timeoutMs: 50,
  });

  await assert.rejects(
    () => transport.request(REQUEST_STATUS),
    (error) => {
      assert.equal(error.code, 'native_host_error');
      assert.equal(error.message, 'native_host_error');
      assert.equal(error.message.includes('/Users/'), false);
      assert.equal(error.message.includes('Specified'), false);
      assert.equal(error.message.includes('host-manifest'), false);
      return true;
    },
  );
});

test('超时：固定一次性 timer、到点拒绝为 timeout、清 timer、迟到回调不重试', async () => {
  const clock = fakeClock();
  const { chromeApi, calls, callbacks } = fakeChrome();
  const transport = createChromeTransport({
    chromeApi,
    setTimeoutFn: clock.setTimeoutFn,
    clearTimeoutFn: clock.clearTimeoutFn,
    timeoutMs: 50,
  });

  const promise = transport.request(REQUEST_VERSION);
  assert.equal(calls.length, 1);
  assert.deepEqual(clock.scheduled.map((entry) => entry.ms), [50], '必须使用注入的固定上限');
  assert.equal(clock.pending, 1);

  clock.fireNext();
  await assert.rejects(promise, (error) => error.code === 'timeout' && error.message === 'timeout');
  assert.equal(clock.pending, 0);
  assert.deepEqual(clock.cleared, [clock.scheduled[0].id], '超时应清掉 timer');

  // 真实回调迟到：忽略，不再发第二条请求。
  callbacks[0]({ protocol: PROTOCOL_VERSION, version: '0.1.0' });
  assert.equal(calls.length, 1);
});

test('超时：runProbe 在 version 超时后立即停止，不发 status，结果为不可用', async () => {
  const clock = fakeClock();
  const { chromeApi, calls } = fakeChrome();
  const transport = createChromeTransport({
    chromeApi,
    setTimeoutFn: clock.setTimeoutFn,
    clearTimeoutFn: clock.clearTimeoutFn,
    timeoutMs: 50,
  });

  const promise = runProbe(transport);
  assert.equal(calls.length, 1);

  clock.fireNext();
  const result = await promise;

  assert.equal(result.state, PROBE_STATE.UNAVAILABLE);
  assert.equal(result.reason, 'timeout');
  assert.equal(calls.length, 1, '超时后不应继续发 status');
});

test('超时：控制器不会永久 pending；迟到回调不改变结果', async () => {
  const clock = fakeClock();
  const { chromeApi, calls, callbacks } = fakeChrome();
  const transport = createChromeTransport({
    chromeApi,
    setTimeoutFn: clock.setTimeoutFn,
    clearTimeoutFn: clock.clearTimeoutFn,
    timeoutMs: 50,
  });
  const results = [];
  const controller = createProbeController({ transport, onResult: (result) => results.push(result) });

  const promise = controller.run();
  assert.equal(controller.running, true);
  assert.equal(calls.length, 1);

  clock.fireNext();
  const result = await promise;

  assert.equal(result.state, PROBE_STATE.UNAVAILABLE);
  assert.equal(results.length, 1);
  assert.equal(controller.running, false);

  callbacks[0]({ protocol: PROTOCOL_VERSION, version: '0.1.0' });
  await Promise.resolve();
  assert.equal(results.length, 1, '迟到回调不应产生第二个结果');
  assert.equal(calls.length, 1, '迟到回调不应触发重试');
});

test('成功响应会清掉一次性 timer', async () => {
  const clock = fakeClock();
  const { chromeApi, calls } = fakeChrome({ respond: () => ({ protocol: PROTOCOL_VERSION }) });
  const transport = createChromeTransport({
    chromeApi,
    setTimeoutFn: clock.setTimeoutFn,
    clearTimeoutFn: clock.clearTimeoutFn,
    timeoutMs: 50,
  });

  const response = await transport.request(REQUEST_VERSION);

  assert.deepEqual(response, { protocol: PROTOCOL_VERSION });
  assert.equal(calls.length, 1);
  assert.equal(clock.pending, 0);
  assert.equal(clock.cleared.length, 1);
});

test('用户触发：控制器在 run() 之前不发请求，重复点击不会重复发', async () => {
  const { transport, log } = mockTransport([VERSION_OK, STATUS_OK, VERSION_OK, STATUS_OK]);
  const results = [];
  const controller = createProbeController({
    transport,
    onResult: (result) => results.push(result),
  });

  assert.equal(log.length, 0, '创建控制器不应发请求');
  assert.equal(controller.running, false);

  const first = controller.run();
  const second = controller.run();
  assert.equal(first, second, '探测进行中再次触发应复用同一个 promise');
  await first;

  assert.equal(log.length, 2);
  assert.equal(results.length, 1);
  assert.equal(controller.last.state, PROBE_STATE.READY);
});

test('用户触发：bindProbeButton 注册时不探测，点击后先 onStart 再探测一次', async () => {
  const { transport, log } = mockTransport([VERSION_OK, STATUS_OK]);
  const starts = [];
  const results = [];
  const listeners = [];
  const button = {
    addEventListener(name, handler) {
      listeners.push({ name, handler });
    },
    click() {
      for (const listener of listeners) {
        if (listener.name === 'click') listener.handler();
      }
    },
  };

  const controller = bindProbeButton({
    button,
    transport,
    onStart: () => starts.push('probing'),
    onResult: (result) => results.push(result),
  });

  assert.equal(log.length, 0, '注册点击监听时不应探测');
  assert.equal(starts.length, 0);
  assert.equal(listeners.length, 1);

  button.click();
  await controller.run();

  assert.equal(starts.length, 1, '点击后应立刻进入探测中');
  assert.equal(log.length, 2);
  assert.equal(results.length, 1);
  assert.equal(results[0].state, PROBE_STATE.READY);
});

test('结果文案：五种状态标签固定，且不声称已接入 Polter/Gemini', () => {
  const labels = Object.values(PROBE_STATE_LABELS);
  assert.deepEqual(
    [...labels].sort(),
    ['不可用', '探测中', '版本不兼容', '本机探针未连接', '本机固定探针已应答'].sort(),
  );
  for (const label of labels) {
    assert.equal(label.includes('已接'), false, `标签不应声称已接入：${label}`);
  }
  assert.ok(PROBE_NOTICE.includes('不代表已接入'));

  const start = describeProbeStart();
  assert.equal(start.state, PROBE_STATE.PROBING);
  assert.equal(start.label, '探测中');
  assert.ok(start.detail.includes('固定超时'));

  const ready = describeProbeResult({
    state: PROBE_STATE.READY,
    version: '0.1.0',
    hostStatus: 'not-connected',
  });
  assert.equal(ready.label, '本机固定探针已应答');
  assert.ok(ready.detail.includes('0.1.0'));
  assert.ok(ready.detail.includes('not-connected'));
  assert.ok(ready.detail.includes('Gemini / Polter CLI 未接入'));
  assert.ok(ready.detail.includes('不验证发布者或模型身份'));

  const incompatible = describeProbeResult({
    state: PROBE_STATE.INCOMPATIBLE,
    reason: 'protocol_mismatch',
  });
  assert.equal(incompatible.label, '版本不兼容');
  assert.ok(incompatible.detail.includes('不兼容'));

  const missing = describeProbeResult({ state: PROBE_STATE.NOT_CONNECTED, reason: 'host_not_connected' });
  assert.equal(missing.label, '本机探针未连接');
  assert.ok(missing.detail.includes('没有找到'));

  const timedOut = describeProbeResult({ state: PROBE_STATE.UNAVAILABLE, reason: 'timeout' });
  assert.equal(timedOut.label, '不可用');
  assert.ok(timedOut.detail.includes('超时'));

  const unknown = describeProbeResult({ state: PROBE_STATE.UNAVAILABLE, reason: 'no-such-reason' });
  assert.equal(unknown.label, '不可用');
  assert.equal(unknown.detail, '本地 host 探测失败。');
});

test('不可用 transport：available=false；直接请求也归一化拒绝', async () => {
  const clock = fakeClock();
  const transport = createChromeTransport({
    chromeApi: {},
    setTimeoutFn: clock.setTimeoutFn,
    clearTimeoutFn: clock.clearTimeoutFn,
    timeoutMs: 50,
  });

  assert.equal(transport.available, false);
  await assert.rejects(
    () => transport.request(REQUEST_STATUS),
    (error) => error.code === 'native_host_error' && error.message === 'native_host_error',
  );
  assert.equal(clock.scheduled.length, 0);
});

test('解析函数是纯函数：不修改入参，重复调用结果一致', () => {
  const versionResponse = { protocol: PROTOCOL_VERSION, version: '0.1.0' };
  const statusResponse = { protocol: PROTOCOL_VERSION, status: HOST_STATUS.NOT_CONNECTED };
  const before = JSON.stringify([versionResponse, statusResponse]);

  assert.deepEqual(parseVersionResponse(versionResponse), { ok: true, version: '0.1.0' });
  assert.deepEqual(parseStatusResponse(statusResponse), { ok: true, status: 'not-connected' });
  assert.deepEqual(parseVersionResponse(versionResponse), { ok: true, version: '0.1.0' });

  assert.equal(JSON.stringify([versionResponse, statusResponse]), before, '解析不应修改入参');
});
