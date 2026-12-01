//! localStorage 编解码：只保留模拟 UI 需要的非敏感字段。
//!
//! 损坏、版本不符或字段不合法时回退到初始状态，并给出可显示的警告码。
//! 解码是纯函数，不读写存储。

import {
  ALL_STATUSES,
  DISCONNECT_REASON,
  WORKER_IDS,
  createInitialState,
} from './model.js';

export const STORAGE_VERSION = 1;

export const CODEC_WARNING = Object.freeze({
  INVALID_JSON: 'invalid_json',
  INVALID_VERSION: 'invalid_version',
  INVALID_BINDING: 'invalid_binding',
});

export const CODEC_WARNING_LABELS = Object.freeze({
  [CODEC_WARNING.INVALID_JSON]: '本地模拟状态不是合法 JSON，已回退到初始状态',
  [CODEC_WARNING.INVALID_VERSION]: '本地模拟状态版本不符，已回退到初始状态',
  [CODEC_WARNING.INVALID_BINDING]: '本地模拟状态字段不合法，已回退到初始状态',
});

const DISCONNECT_REASONS = new Set(Object.values(DISCONNECT_REASON));
const STRING_FIELDS = ['label', 'taskAlias', 'cliSessionAlias'];
const BOOLEAN_FIELDS = ['associated', 'expired', 'headerVisible'];

function pickBinding(binding) {
  return {
    workerId: binding.workerId,
    label: binding.label,
    taskAlias: binding.taskAlias,
    cliSessionAlias: binding.cliSessionAlias,
    status: binding.status,
    associated: binding.associated,
    expired: binding.expired,
    headerVisible: binding.headerVisible,
    disconnectReason: binding.disconnectReason,
    expiresAt: binding.expiresAt,
    revision: binding.revision,
  };
}

export function encodeState(state) {
  const bindings = {};
  for (const workerId of WORKER_IDS) {
    const binding = state?.bindings?.[workerId];
    bindings[workerId] = binding ? pickBinding(binding) : null;
  }
  return JSON.stringify({ version: STORAGE_VERSION, bindings });
}

function isValidBinding(workerId, binding) {
  if (!binding || typeof binding !== 'object' || Array.isArray(binding)) return false;
  if (binding.workerId !== workerId) return false;
  if (!STRING_FIELDS.every((field) => typeof binding[field] === 'string' && binding[field].length > 0)) {
    return false;
  }
  if (!ALL_STATUSES.includes(binding.status)) return false;
  if (!BOOLEAN_FIELDS.every((field) => typeof binding[field] === 'boolean')) return false;
  if (binding.disconnectReason !== null && !DISCONNECT_REASONS.has(binding.disconnectReason)) {
    return false;
  }
  if (!Number.isFinite(binding.expiresAt)) return false;
  if (!Number.isInteger(binding.revision) || binding.revision < 0) return false;
  return true;
}

function fallback({ now, ttlMs, warning }) {
  return {
    state: createInitialState({ now, ttlMs }),
    recovered: true,
    warning,
  };
}

export function decodeState(raw, { now = Date.now(), ttlMs } = {}) {
  if (raw === null || raw === undefined || raw === '') {
    return { state: createInitialState({ now, ttlMs }), recovered: false, warning: null };
  }
  if (typeof raw !== 'string') {
    return fallback({ now, ttlMs, warning: CODEC_WARNING.INVALID_JSON });
  }

  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return fallback({ now, ttlMs, warning: CODEC_WARNING.INVALID_JSON });
  }

  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    return fallback({ now, ttlMs, warning: CODEC_WARNING.INVALID_JSON });
  }
  if (parsed.version !== STORAGE_VERSION) {
    return fallback({ now, ttlMs, warning: CODEC_WARNING.INVALID_VERSION });
  }

  const source = parsed.bindings;
  if (!source || typeof source !== 'object' || Array.isArray(source)) {
    return fallback({ now, ttlMs, warning: CODEC_WARNING.INVALID_BINDING });
  }

  const keys = Object.keys(source);
  if (keys.length !== WORKER_IDS.length) {
    return fallback({ now, ttlMs, warning: CODEC_WARNING.INVALID_BINDING });
  }
  for (const workerId of WORKER_IDS) {
    if (!Object.prototype.hasOwnProperty.call(source, workerId)) {
      return fallback({ now, ttlMs, warning: CODEC_WARNING.INVALID_BINDING });
    }
    if (!isValidBinding(workerId, source[workerId])) {
      return fallback({ now, ttlMs, warning: CODEC_WARNING.INVALID_BINDING });
    }
  }

  return {
    state: {
      version: STORAGE_VERSION,
      bindings: {
        A: pickBinding(source.A),
        B: pickBinding(source.B),
      },
    },
    recovered: false,
    warning: null,
  };
}
