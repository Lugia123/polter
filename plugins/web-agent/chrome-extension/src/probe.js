//! Chrome Native Messaging 固定 version/status 探针（A5）。
//!
//! 只做一件事：当用户主动点击按钮时，通过 Chrome 的
//! `runtime.sendNativeMessage` 向固定 host 名发送**两条固定请求**
//! （`{"type":"version"}` 与 `{"type":"status"}`），并严格解析两条固定响应。
//! 没有任意载荷入口，不读取网页、不联网、不执行命令、不转发 CLI，也不自动探测。
//!
//! transport 可注入：单位测试用 Mock 记录发出的每条消息并回放固定响应；
//! 浏览器里由 `createChromeTransport` 接到 Chrome 的 sendNativeMessage。
//! 本文件是本扩展里**唯一**的 nativeMessaging 调用点，静态审计只放行这一处。
//!
//! 安全边界：
//! - `request(candidate)` 不转发调用方对象；只接受精确等于两条固定查询的输入，
//!   并按白名单映射回**冻结常量**后交给 Chrome；额外/未知/不合法字段直接拒绝，
//!   一次 `sendNativeMessage` 都不发。
//! - 每次查询有一个固定上限的一次性 timer；到点即失败，不重试；迟到的真实回调
//!   被忽略，按钮不会永久停在 pending。
//! - `lastError` 归一化成内部错误码，不把 host 路径或原始错误文本带到上层或界面。

export const HOST_NAME = 'com.polter.gemini_web.probe';

/// 与 native-host 的 `protocol_version` 一致；不匹配即「版本不兼容」。
export const PROTOCOL_VERSION = 1;

/// 由 manifest.json 的固定公开 key 派生；host manifest 模板的
/// allowed_origins 必须与它逐字一致。测试会从 key 静态重算并比对。
export const EXTENSION_ID = 'kfncngcfohmfhebnnpfickijiefheieb';

/// Only reports the identity of the extension executing this page, not the
/// presence of an extension in other browser profiles or its publisher.
export function currentExtensionMatches(chromeApi = globalThis.chrome) {
  return chromeApi?.runtime?.id === EXTENSION_ID;
}

/// Only the extension's own manifest, never caller-supplied data.
export function currentExtensionVersion(chromeApi = globalThis.chrome) {
  return chromeApi?.runtime?.getManifest?.()?.version;
}


/// 本预览仅认已知的固定 component version；同协议但新版本也须另行验证。
export const COMPONENT_VERSION = '0.1.0';
export const VERSION_PATTERN = /^\d+\.\d+\.\d+$/;

export const HOST_STATUS = Object.freeze({ NOT_CONNECTED: 'not-connected' });

export const QUERY = Object.freeze({ VERSION: 'version', STATUS: 'status' });

/// 允许发送的全部请求。两者都是冻结常量，探针不会拼接任何外部数据。
export const REQUEST_VERSION = Object.freeze({ type: QUERY.VERSION });
export const REQUEST_STATUS = Object.freeze({ type: QUERY.STATUS });

/// 每条固定查询的硬上限（一次探测最多两条，因此整体有界）。
export const PROBE_TIMEOUT_MS = 3000;

/// 归一化后的传输错误码。原始 Chrome 错误文本不会越过 transport 边界。
export const TRANSPORT_ERROR = Object.freeze({
  UNKNOWN_QUERY: 'unknown_query',
  TIMEOUT: 'timeout',
  NATIVE_HOST: 'native_host_error',
});

export const PROBE_STATE = Object.freeze({
  PROBING: 'probing',
  READY: 'ready',
  NOT_CONNECTED: 'not_connected',
  INCOMPATIBLE: 'incompatible',
  UNAVAILABLE: 'unavailable',
});

export const PROBE_STATE_LABELS = Object.freeze({
  [PROBE_STATE.PROBING]: '探测中',
  [PROBE_STATE.READY]: '本机固定探针已应答',
  [PROBE_STATE.NOT_CONNECTED]: '本机探针未连接',
  [PROBE_STATE.INCOMPATIBLE]: '版本不兼容',
  [PROBE_STATE.UNAVAILABLE]: '不可用',
});

export const PROBE_NOTICE =
  '仅探测本地 Native Host 的固定 version/status 响应；不代表已接入 Polter 或 Gemini，也不读取网页、不联网。';

const VERSION_KEYS = Object.freeze(['protocol', 'version']);
const STATUS_KEYS = Object.freeze(['protocol', 'status']);

const REASON_DETAILS = Object.freeze({
  transport_unavailable: '当前环境没有可用的 Native Messaging 接口。',
  host_not_connected: '没有找到本地 host，或连接已断开。',
  protocol_mismatch: '本地 host 的 protocol 与本扩展不兼容。',
  response_not_object: '本地 host 的响应不是 JSON 对象。',
  unexpected_fields: '本地 host 的响应含有预期之外的字段。',
  protocol_not_integer: '本地 host 的 protocol 字段不是整数。',
  version_field_invalid: '本地 host 的 version 字段不合法。',
  component_version_mismatch: '本地 host 的组件版本尚未验证。',
  unknown_status: '本地 host 返回了未知的 status。',
  timeout: '本地 host 未在固定超时内应答。',
  unknown_query: '探针拒绝了一个不在白名单内的查询。',
});

function isPlainObject(value) {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function hasExactKeys(object, expected) {
  const keys = Object.keys(object);
  if (keys.length !== expected.length) return false;
  return expected.every((key) => Object.prototype.hasOwnProperty.call(object, key));
}

/// 把调用方给的候选对象映射回冻结常量。不是恰好 `{type:"version"}` 或
/// `{type:"status"}` 的一律返回 null；调用方对象本身永远不会被转发。
export function resolveFixedRequest(candidate) {
  if (!isPlainObject(candidate)) return null;
  if (!hasExactKeys(candidate, ['type'])) return null;
  if (candidate.type === QUERY.VERSION) return REQUEST_VERSION;
  if (candidate.type === QUERY.STATUS) return REQUEST_STATUS;
  return null;
}

function transportError(code) {
  const error = new Error(code);
  error.code = code;
  return error;
}

/// 两条响应共用的信封校验：对象、字段集合精确、protocol 为整数且匹配。
function parseEnvelope(response, expectedKeys) {
  if (!isPlainObject(response)) {
    return { ok: false, state: PROBE_STATE.UNAVAILABLE, reason: 'response_not_object' };
  }
  if (!hasExactKeys(response, expectedKeys)) {
    return { ok: false, state: PROBE_STATE.UNAVAILABLE, reason: 'unexpected_fields' };
  }
  if (!Number.isInteger(response.protocol)) {
    return { ok: false, state: PROBE_STATE.UNAVAILABLE, reason: 'protocol_not_integer' };
  }
  if (response.protocol !== PROTOCOL_VERSION) {
    return { ok: false, state: PROBE_STATE.INCOMPATIBLE, reason: 'protocol_mismatch' };
  }
  return { ok: true };
}

/**
 * 严格解析 `{"protocol":1,"version":"0.1.0"}`。
 * 额外字段、缺失字段、非整数 protocol、非法 version 都明确失败。
 */
export function parseVersionResponse(response) {
  const envelope = parseEnvelope(response, VERSION_KEYS);
  if (!envelope.ok) return envelope;

  const { version } = response;
  if (typeof version !== 'string' || !VERSION_PATTERN.test(version)) {
    return { ok: false, state: PROBE_STATE.UNAVAILABLE, reason: 'version_field_invalid' };
  }
  if (version !== COMPONENT_VERSION) {
    return { ok: false, state: PROBE_STATE.INCOMPATIBLE, reason: 'component_version_mismatch' };
  }
  return { ok: true, version };
}

/**
 * 严格解析 `{"protocol":1,"status":"not-connected"}`。
 * 除固定 `not-connected` 外的任何 status 都视为未知数据。
 */
export function parseStatusResponse(response) {
  const envelope = parseEnvelope(response, STATUS_KEYS);
  if (!envelope.ok) return envelope;

  if (response.status !== HOST_STATUS.NOT_CONNECTED) {
    return { ok: false, state: PROBE_STATE.UNAVAILABLE, reason: 'unknown_status' };
  }
  return { ok: true, status: response.status };
}

function failure(state, reason) {
  return {
    state,
    label: PROBE_STATE_LABELS[state],
    reason,
    version: null,
    hostStatus: null,
  };
}

function classifyTransportError(error) {
  if (error?.code === TRANSPORT_ERROR.TIMEOUT) {
    return failure(PROBE_STATE.UNAVAILABLE, 'timeout');
  }
  if (error?.code === TRANSPORT_ERROR.UNKNOWN_QUERY) {
    return failure(PROBE_STATE.UNAVAILABLE, 'unknown_query');
  }
  return failure(PROBE_STATE.NOT_CONNECTED, 'host_not_connected');
}

/**
 * 运行一次探测：先 version，后 status。
 * 任何一步失败都停在那个状态，不会继续发后续请求；超时同样立即停止，不重试。
 */
export async function runProbe(transport) {
  if (!transport || transport.available !== true) {
    return failure(PROBE_STATE.UNAVAILABLE, 'transport_unavailable');
  }

  let versionResponse;
  try {
    versionResponse = await transport.request(REQUEST_VERSION);
  } catch (error) {
    return classifyTransportError(error);
  }

  const version = parseVersionResponse(versionResponse);
  if (!version.ok) return failure(version.state, version.reason);

  let statusResponse;
  try {
    statusResponse = await transport.request(REQUEST_STATUS);
  } catch (error) {
    return classifyTransportError(error);
  }

  const status = parseStatusResponse(statusResponse);
  if (!status.ok) return failure(status.state, status.reason);

  return {
    state: PROBE_STATE.READY,
    label: PROBE_STATE_LABELS[PROBE_STATE.READY],
    reason: null,
    version: version.version,
    hostStatus: status.status,
  };
}

/// 点击后、结果回来前的明确状态；UI 用它显示「探测中」。
export function describeProbeStart() {
  return {
    state: PROBE_STATE.PROBING,
    label: PROBE_STATE_LABELS[PROBE_STATE.PROBING],
    detail: '正在向本地 host 发送固定的 version/status 请求；无响应会在固定超时后显示不可用。',
  };
}

/// 把探测结果变成界面上显示的一行标题和一行说明，不包含任何「已接入」措辞。
export function describeProbeResult(result) {
  const state = result?.state ?? PROBE_STATE.UNAVAILABLE;
  if (state === PROBE_STATE.PROBING) return describeProbeStart();

  const label = PROBE_STATE_LABELS[state] ?? PROBE_STATE_LABELS[PROBE_STATE.UNAVAILABLE];

  if (state === PROBE_STATE.READY) {
    return {
      state,
      label,
      detail: `host protocol ${PROTOCOL_VERSION} · version ${result.version} · status ${result.hostStatus}；不验证发布者或模型身份；Gemini / Polter CLI 未接入`,
    };
  }

  return {
    state,
    label,
    detail: REASON_DETAILS[result?.reason] ?? '本地 host 探测失败。',
  };
}

/**
 * 探测控制器：只有显式调用 run() 才会发请求；同一时刻不重复探测。
 */
export function createProbeController({ transport, onResult = () => {} } = {}) {
  let pending = null;
  let last = null;

  function run() {
    if (pending) return pending;
    pending = runProbe(transport)
      .then((result) => {
        last = result;
        onResult(result);
        return result;
      })
      .finally(() => {
        pending = null;
      });
    return pending;
  }

  return {
    run,
    get running() {
      return pending !== null;
    },
    get last() {
      return last;
    },
  };
}

/**
 * 把「用户点击」接到探测上：注册时**不发任何请求**，只有 click 才 onStart + run()。
 * 返回控制器，便于测试观察。
 */
export function bindProbeButton({ button, transport, onStart = () => {}, onResult = () => {} }) {
  const controller = createProbeController({ transport, onResult });
  button.addEventListener('click', () => {
    onStart();
    controller.run();
  });
  return controller;
}

/**
 * Chrome 适配器。传 chromeApi / timer 便于测试；不传时用 globalThis.chrome。
 * 这是本扩展唯一的 nativeMessaging 调用点：固定 host 名、固定消息对象。
 *
 * 安全边界与有界性都在这里：
 * - 只接受两条白名单查询，并映射回冻结常量；其它输入 0 次调用、直接拒绝；
 * - 每次查询一个一次性 timer；到点拒绝为 `timeout`，清 timer；
 * - 迟到的真实回调被 settle-once 忽略，不重试；
 * - `lastError` 归一化为 `native_host_error`，不泄露原始文本。
 */
export function createChromeTransport({
  chromeApi = globalThis.chrome,
  setTimeoutFn = (fn, delay) => setTimeout(fn, delay),
  clearTimeoutFn = (handle) => clearTimeout(handle),
  timeoutMs = PROBE_TIMEOUT_MS,
} = {}) {
  const runtime = chromeApi?.runtime;
  const available = typeof runtime?.sendNativeMessage === 'function';

  return {
    available,
    request(candidate) {
      const canonical = resolveFixedRequest(candidate);
      if (!canonical) {
        return Promise.reject(transportError(TRANSPORT_ERROR.UNKNOWN_QUERY));
      }
      if (!available) {
        return Promise.reject(transportError(TRANSPORT_ERROR.NATIVE_HOST));
      }

      return new Promise((resolve, reject) => {
        let settled = false;
        let handle = null;

        const settle = (finish, value) => {
          if (settled) return; // 迟到的真实回调：忽略，不重试
          settled = true;
          if (handle !== null) {
            clearTimeoutFn(handle);
            handle = null;
          }
          finish(value);
        };

        handle = setTimeoutFn(
          () => settle(reject, transportError(TRANSPORT_ERROR.TIMEOUT)),
          timeoutMs,
        );

        try {
          runtime.sendNativeMessage(HOST_NAME, canonical, (response) => {
            if (runtime.lastError) {
              settle(reject, transportError(TRANSPORT_ERROR.NATIVE_HOST));
              return;
            }
            settle(resolve, response);
          });
        } catch {
          settle(reject, transportError(TRANSPORT_ERROR.NATIVE_HOST));
        }
      });
    },
  };
}
