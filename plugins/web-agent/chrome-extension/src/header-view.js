//! 本地合成测试页的只读状态头视图模型。
//!
//! 这个模块只把绑定转换成可渲染字段，不提供任何动作。
//! 状态头本身是状态装饰，不是授权面；显示/移除都必须回到可信扩展 UI 确认。

import { STATUS, STATUS_LABELS, isExpired } from './model.js';

const HEADER_STATUSES = new Set([STATUS.LINKED, STATUS.QUEUED, STATUS.BUSY]);

export const HEADER_KIND = 'polter-local-synthetic';

export function buildHeaderViewModel(binding, { now = Date.now() } = {}) {
  if (!binding) return null;
  if (!binding.headerVisible) return null;
  if (isExpired(binding, now)) return null;
  if (!binding.associated) return null;
  if (!HEADER_STATUSES.has(binding.status)) return null;

  return {
    kind: HEADER_KIND,
    title: 'Polter 本地合成状态头',
    notice: '仅用于本地合成测试页，不是真实网站，也不构成任何授权。',
    workerId: binding.workerId,
    workerLabel: binding.label,
    taskAlias: binding.taskAlias,
    cliSessionAlias: binding.cliSessionAlias,
    status: binding.status,
    statusLabel: STATUS_LABELS[binding.status] ?? '未知',
    expiresAt: binding.expiresAt,
    actions: [],
  };
}

export function formatExpiresAt(expiresAt) {
  if (!Number.isFinite(expiresAt)) return '未知';
  const date = new Date(expiresAt);
  if (Number.isNaN(date.getTime())) return '未知';
  return date.toLocaleString('zh-CN', { hour12: false });
}
