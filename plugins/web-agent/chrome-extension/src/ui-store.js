//! 浏览器侧的模拟状态持久化（localStorage）。
//!
//! 只保存绑定状态等非敏感 UI 元数据；不保存交接文本、网页内容或账号信息。
//! 测试页只调用 readState，不调用 writeState。

import { encodeWorkspace as encodeManualMetadata } from './text-record.js';
import { applyExpiry } from './model.js';
import { decodeState, encodeState } from './codec.js';

export const STORAGE_KEY = 'polter.synthetic.bindings.v1';

export function readState({ now = Date.now() } = {}) {
  let raw = null;
  let storageError = false;
  try {
    raw = window.localStorage.getItem(STORAGE_KEY);
  } catch {
    storageError = true;
  }

  const decoded = decodeState(raw, { now });
  return {
    ...decoded,
    storageError,
    state: applyExpiry(decoded.state, { now }),
  };
}

export function writeState(state) {
  try {
    window.localStorage.setItem(STORAGE_KEY, encodeState(state));
    return true;
  } catch {
    return false;
  }
}

// Manual workspace uses a separate key and never stores bodies.
const MANUAL_KEY = 'polter.manual.metadata.v1';
export function readManualMetadata() {
  return window.localStorage.getItem(MANUAL_KEY);
}
export function writeManualMetadata(records) {
  window.localStorage.setItem(MANUAL_KEY, encodeManualMetadata(records));
}
export function deleteManualMetadata() {
  window.localStorage.removeItem(MANUAL_KEY);
}
