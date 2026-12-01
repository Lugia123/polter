//! 本地合成测试页的纯函数选择与视图模型。
//!
//! 关键负控：缺失或未知的 worker 参数绝不回退到 A。没有精确匹配时
//! workerId/binding/header 全部为 null，页面明确显示「未渲染任何状态头」。

import { WORKER_IDS, getBinding } from './model.js';
import { buildHeaderViewModel } from './header-view.js';

export const WORKER_SELECTION = Object.freeze({
  MISSING: 'missing',
  UNKNOWN: 'unknown',
});

export function resolveWorkerSelection(rawWorker) {
  if (rawWorker === null || rawWorker === undefined || rawWorker === '') {
    return {
      ok: false,
      reason: WORKER_SELECTION.MISSING,
      requested: null,
      workerId: null,
    };
  }
  if (typeof rawWorker !== 'string' || !WORKER_IDS.includes(rawWorker)) {
    return {
      ok: false,
      reason: WORKER_SELECTION.UNKNOWN,
      requested: rawWorker,
      workerId: null,
    };
  }
  return {
    ok: true,
    reason: null,
    requested: rawWorker,
    workerId: rawWorker,
  };
}

export function buildTestPageView({ state, requestedWorker = null, now = Date.now() } = {}) {
  const selection = resolveWorkerSelection(requestedWorker);

  if (!selection.ok) {
    return {
      ok: false,
      selection,
      workerId: null,
      binding: null,
      header: null,
      notice:
        selection.reason === WORKER_SELECTION.MISSING
          ? '未指定 worker 参数；本页不渲染任何 worker 状态头。'
          : `未知 worker 参数「${String(selection.requested)}」；本页不渲染任何 worker 状态头。`,
    };
  }

  const binding = getBinding(state, selection.workerId);
  if (!binding) {
    return {
      ok: false,
      selection,
      workerId: selection.workerId,
      binding: null,
      header: null,
      notice: `没有找到 Worker ${selection.workerId} 的本地模拟绑定；本页不渲染任何状态头。`,
    };
  }

  return {
    ok: true,
    selection,
    workerId: selection.workerId,
    binding,
    header: buildHeaderViewModel(binding, { now }),
    notice: null,
  };
}
