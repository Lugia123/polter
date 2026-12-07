//! 纯本地、纯函数的模拟绑定状态机（A2 UI 骨架）。
//!
//! 本模块不接触浏览器、网络、Native Messaging 或真实账号。它只描述两个
//! 合成 worker（A/B）的模拟状态，供扩展页面渲染和 Node 内置测试使用。
//! 所有写操作都返回新状态，不修改入参；所有用户动作都要求显式确认。

export const WORKER_IDS = Object.freeze(['A', 'B']);

export const STATUS = Object.freeze({
  PENDING_VERIFY: 'pending_verify',
  LINKED: 'linked',
  QUEUED: 'queued',
  BUSY: 'busy',
  DISCONNECTED: 'disconnected',
});

export const ALL_STATUSES = Object.freeze(Object.values(STATUS));

export const STATUS_LABELS = Object.freeze({
  [STATUS.PENDING_VERIFY]: '待核对',
  [STATUS.LINKED]: '已关联',
  [STATUS.QUEUED]: '排队',
  [STATUS.BUSY]: '忙',
  [STATUS.DISCONNECTED]: '断连',
});

export const DISCONNECT_REASON = Object.freeze({
  LINK_LOST: 'link_lost',
  UNBOUND: 'unbound',
  EXPIRED: 'expired',
});

export const DISCONNECT_REASON_LABELS = Object.freeze({
  [DISCONNECT_REASON.LINK_LOST]: '连接断开',
  [DISCONNECT_REASON.UNBOUND]: '已解绑',
  [DISCONNECT_REASON.EXPIRED]: '已过期',
});

export const ERROR = Object.freeze({
  UNKNOWN_WORKER: 'unknown_worker',
  UNKNOWN_ACTION: 'unknown_action',
  UNKNOWN_STATUS: 'unknown_status',
  CONFIRMATION_REQUIRED: 'confirmation_required',
  ILLEGAL_TRANSITION: 'illegal_transition',
  NOT_ASSOCIATED: 'not_associated',
  EXPIRED: 'expired',
  HEADER_ALREADY_VISIBLE: 'header_already_visible',
  HEADER_NOT_VISIBLE: 'header_not_visible',
});

export const ERROR_LABELS = Object.freeze({
  [ERROR.UNKNOWN_WORKER]: '未知的模拟 worker',
  [ERROR.UNKNOWN_ACTION]: '未知动作',
  [ERROR.UNKNOWN_STATUS]: '未知状态',
  [ERROR.CONFIRMATION_REQUIRED]: '需要先勾选人工确认',
  [ERROR.ILLEGAL_TRANSITION]: '当前状态不允许这个动作',
  [ERROR.NOT_ASSOCIATED]: '当前没有已关联的绑定',
  [ERROR.EXPIRED]: '绑定已过期，需要重新核对',
  [ERROR.HEADER_ALREADY_VISIBLE]: '状态头已经显示',
  [ERROR.HEADER_NOT_VISIBLE]: '当前没有显示状态头',
});

const DEFAULT_TTL_MS = 30 * 60 * 1000;
const ASSOCIATED_STATUSES = new Set([STATUS.LINKED, STATUS.QUEUED, STATUS.BUSY]);

function makeBinding({ workerId, status, associated, now, ttlMs }) {
  return {
    workerId,
    label: `模拟 Worker ${workerId}`,
    taskAlias: `T-SYNTH-${workerId}`,
    cliSessionAlias: `codex-sim-${workerId.toLowerCase()}`,
    status,
    associated,
    expired: false,
    headerVisible: false,
    disconnectReason: null,
    expiresAt: now + ttlMs,
    revision: 0,
  };
}

/**
 * 创建两个初始模拟绑定：
 * A 处于「待核对」，B 处于「已关联」。两者完全独立。
 */
export function createInitialState({ now = Date.now(), ttlMs = DEFAULT_TTL_MS } = {}) {
  return {
    version: 1,
    bindings: {
      A: makeBinding({
        workerId: 'A',
        status: STATUS.PENDING_VERIFY,
        associated: false,
        now,
        ttlMs,
      }),
      B: makeBinding({
        workerId: 'B',
        status: STATUS.LINKED,
        associated: true,
        now,
        ttlMs,
      }),
    },
  };
}

export function getBinding(state, workerId) {
  if (!state || !state.bindings) return null;
  if (!Object.prototype.hasOwnProperty.call(state.bindings, workerId)) return null;
  return state.bindings[workerId] ?? null;
}

export function isExpired(binding, now = Date.now()) {
  if (!binding) return true;
  if (binding.expired) return true;
  return !Number.isFinite(binding.expiresAt) || now >= binding.expiresAt;
}

function updateBinding(state, workerId, next) {
  return {
    ...state,
    bindings: {
      ...state.bindings,
      [workerId]: next,
    },
  };
}

function fail(state, error) {
  return { ok: false, error, state };
}

function succeed(state, workerId) {
  return { ok: true, state, binding: state.bindings[workerId] };
}

/**
 * 安全删除：任何已过期绑定自动变为断连（已过期）并移除状态头。
 * 这不是用户动作，因此不需要确认；它是设计要求的失效即删除。
 * 返回同一个对象表示没有变化。
 */
export function applyExpiry(state, { now = Date.now() } = {}) {
  if (!state || !state.bindings) return state;
  let changed = false;
  const bindings = {};

  for (const workerId of WORKER_IDS) {
    const binding = state.bindings[workerId];
    if (!binding) {
      bindings[workerId] = binding;
      continue;
    }

    if (!binding.expired && now >= binding.expiresAt) {
      changed = true;
      bindings[workerId] = {
        ...binding,
        status: STATUS.DISCONNECTED,
        associated: false,
        expired: true,
        headerVisible: false,
        disconnectReason: DISCONNECT_REASON.EXPIRED,
        expiresAt: now,
        revision: binding.revision + 1,
      };
    } else {
      bindings[workerId] = binding;
    }
  }

  return changed ? { ...state, bindings } : state;
}

/**
 * 唯一的写入口。所有动作都要求 options.confirmed === true，
 * 即用户在可信扩展 UI 里主动勾选确认；过期等安全删除由 applyExpiry 负责。
 */
export function applyAction(state, workerId, action, options = {}) {
  const { now = Date.now(), confirmed = false, status: nextStatus } = options;

  if (!WORKER_IDS.includes(workerId)) {
    return fail(state, ERROR.UNKNOWN_WORKER);
  }

  const binding = getBinding(state, workerId);
  if (!binding) {
    return fail(state, ERROR.UNKNOWN_WORKER);
  }

  if (confirmed !== true) {
    return fail(state, ERROR.CONFIRMATION_REQUIRED);
  }

  const expired = isExpired(binding, now);

  switch (action) {
    case 'verify_link': {
      if (expired) return fail(state, ERROR.EXPIRED);
      if (binding.status !== STATUS.PENDING_VERIFY) {
        return fail(state, ERROR.ILLEGAL_TRANSITION);
      }
      const next = {
        ...binding,
        status: STATUS.LINKED,
        associated: true,
        expired: false,
        headerVisible: false,
        disconnectReason: null,
        expiresAt: now + DEFAULT_TTL_MS,
        revision: binding.revision + 1,
      };
      return succeed(updateBinding(state, workerId, next), workerId);
    }

    case 'recheck': {
      if (binding.status !== STATUS.DISCONNECTED) {
        return fail(state, ERROR.ILLEGAL_TRANSITION);
      }
      const next = {
        ...binding,
        status: STATUS.PENDING_VERIFY,
        associated: false,
        expired: false,
        headerVisible: false,
        disconnectReason: null,
        expiresAt: now + DEFAULT_TTL_MS,
        revision: binding.revision + 1,
      };
      return succeed(updateBinding(state, workerId, next), workerId);
    }

    case 'set_status': {
      if (expired) return fail(state, ERROR.EXPIRED);
      if (!binding.associated || !ASSOCIATED_STATUSES.has(binding.status)) {
        return fail(state, ERROR.ILLEGAL_TRANSITION);
      }
      if (!ASSOCIATED_STATUSES.has(nextStatus) || nextStatus === binding.status) {
        return fail(state, ERROR.ILLEGAL_TRANSITION);
      }
      const next = {
        ...binding,
        status: nextStatus,
        revision: binding.revision + 1,
      };
      return succeed(updateBinding(state, workerId, next), workerId);
    }

    case 'disconnect': {
      if (expired) return fail(state, ERROR.EXPIRED);
      if (!binding.associated || !ASSOCIATED_STATUSES.has(binding.status)) {
        return fail(state, ERROR.ILLEGAL_TRANSITION);
      }
      const next = {
        ...binding,
        status: STATUS.DISCONNECTED,
        associated: true,
        headerVisible: false,
        disconnectReason: DISCONNECT_REASON.LINK_LOST,
        revision: binding.revision + 1,
      };
      return succeed(updateBinding(state, workerId, next), workerId);
    }

    case 'unbind': {
      const alreadyUnbound =
        binding.status === STATUS.DISCONNECTED && binding.associated === false;
      if (alreadyUnbound) {
        return fail(state, ERROR.ILLEGAL_TRANSITION);
      }
      const next = {
        ...binding,
        status: STATUS.DISCONNECTED,
        associated: false,
        expired: false,
        headerVisible: false,
        disconnectReason: DISCONNECT_REASON.UNBOUND,
        revision: binding.revision + 1,
      };
      return succeed(updateBinding(state, workerId, next), workerId);
    }

    case 'show_header': {
      if (expired) return fail(state, ERROR.EXPIRED);
      if (!binding.associated) return fail(state, ERROR.NOT_ASSOCIATED);
      if (!ASSOCIATED_STATUSES.has(binding.status)) {
        return fail(state, ERROR.ILLEGAL_TRANSITION);
      }
      if (binding.headerVisible) return fail(state, ERROR.HEADER_ALREADY_VISIBLE);
      const next = {
        ...binding,
        headerVisible: true,
        revision: binding.revision + 1,
      };
      return succeed(updateBinding(state, workerId, next), workerId);
    }

    case 'hide_header': {
      if (!binding.headerVisible) return fail(state, ERROR.HEADER_NOT_VISIBLE);
      const next = {
        ...binding,
        headerVisible: false,
        revision: binding.revision + 1,
      };
      return succeed(updateBinding(state, workerId, next), workerId);
    }

    case 'simulate_expiry': {
      if (expired) return fail(state, ERROR.EXPIRED);
      const next = {
        ...binding,
        status: STATUS.DISCONNECTED,
        associated: false,
        expired: true,
        headerVisible: false,
        disconnectReason: DISCONNECT_REASON.EXPIRED,
        expiresAt: now,
        revision: binding.revision + 1,
      };
      return succeed(updateBinding(state, workerId, next), workerId);
    }

    default:
      return fail(state, ERROR.UNKNOWN_ACTION);
  }
}

/**
 * 把内部状态翻译成可读文案。断连的三种原因分开显示，
 * 避免把「连接断开」「用户解绑」「已过期」当成同一件事。
 */
export function describeStatus(binding, now = Date.now()) {
  if (!binding) return '未知';
  if (isExpired(binding, now)) {
    const reason = DISCONNECT_REASON_LABELS[DISCONNECT_REASON.EXPIRED];
    return `${STATUS_LABELS[STATUS.DISCONNECTED]}（${reason}）`;
  }
  if (
    binding.status === STATUS.DISCONNECTED &&
    binding.disconnectReason &&
    DISCONNECT_REASON_LABELS[binding.disconnectReason]
  ) {
    return `${STATUS_LABELS[STATUS.DISCONNECTED]}（${DISCONNECT_REASON_LABELS[binding.disconnectReason]}）`;
  }
  return STATUS_LABELS[binding.status] ?? '未知';
}

/**
 * 可信扩展 UI 上允许展示的动作。DOM 状态头不提供这些动作。
 */
export function describeActions(binding, now = Date.now()) {
  if (!binding) return [];
  if (isExpired(binding, now) || binding.status === STATUS.DISCONNECTED) {
    return [{ action: 'recheck', label: '重新核对（需确认）' }];
  }
  if (binding.status === STATUS.PENDING_VERIFY) {
    return [
      { action: 'verify_link', label: '核对并关联（需确认）' },
      { action: 'unbind', label: '取消待核对（需确认）' },
    ];
  }

  const actions = [];
  if (binding.status !== STATUS.LINKED) {
    actions.push({ action: 'set_status', status: STATUS.LINKED, label: '模拟空闲（已关联）' });
  }
  if (binding.status !== STATUS.QUEUED) {
    actions.push({ action: 'set_status', status: STATUS.QUEUED, label: '模拟排队' });
  }
  if (binding.status !== STATUS.BUSY) {
    actions.push({ action: 'set_status', status: STATUS.BUSY, label: '模拟忙' });
  }
  actions.push({ action: 'disconnect', label: '模拟断连' });
  actions.push({ action: 'unbind', label: '解绑（需确认）' });
  actions.push(
    binding.headerVisible
      ? { action: 'hide_header', label: '移除状态头（需确认）' }
      : { action: 'show_header', label: '显示状态头（需确认）' },
  );
  actions.push({ action: 'simulate_expiry', label: '模拟过期' });
  return actions;
}
