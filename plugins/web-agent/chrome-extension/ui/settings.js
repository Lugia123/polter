import { readManualMetadata } from '../src/ui-store.js';
import { decodeWorkspace } from '../src/text-record.js';

const summary = document.getElementById('saved-sessions');
try {
  const records = decodeWorkspace(readManualMetadata());
  summary.textContent = records.length ? `打开时快照：已保存 ${records.length} 条人工元数据（恢复为归档）` : '打开时快照：没有已保存的人工记录';
} catch {
  summary.textContent = '打开时快照：无法读取已保存的人工元数据';
}
