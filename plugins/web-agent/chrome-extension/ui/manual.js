import { MAX_TEXT } from '../src/manual.js';
import { workspaceDraft, workspaceImport, workspaceHandoff, workspaceAnswer, workspaceTransition,
  decodeWorkspace, exchange, serializeExchange, parseExchange, ID_FIELDS, MAX_EXCHANGE } from '../src/text-record.js';
import { readManualMetadata, writeManualMetadata, deleteManualMetadata } from '../src/ui-store.js';

const $ = id => document.getElementById(id);
let records = [];
function node(tag, text) {
  const n = document.createElement(tag);
  if (text !== undefined) n.textContent = text;
  return n;
}
function attempt(fn) {
  try {
    fn();
    $('message').textContent = '操作成功（仅本地）';
  } catch (error) {
    $('message').textContent = error instanceof Error ? error.message : '操作失败';
  }
}
function button(text, fn) {
  const b = node('button', text);
  b.className = 'button';
  b.addEventListener('click', () => attempt(fn));
  return b;
}
function field(parent, caption, tag = 'input', limit = 64) {
  const l = node('label', caption);
  l.className = 'field-label';
  const input = node(tag);
  input.autocomplete = 'off';
  if (tag === 'textarea') input.rows = 8;
  input.maxLength = limit;
  l.append(input);
  parent.append(l);
  return input;
}
function checkbox(parent, caption) {
  const l = node('label', caption);
  l.className = 'check';
  const input = node('input');
  input.type = 'checkbox';
  l.prepend(input);
  parent.append(l);
  return input;
}
// Consent belongs to the exact current values of this card, not to the button.
function contentConfirmation(parent, caption, fields) {
  const consent = checkbox(parent, caption + ' 修改任一对应字段后须重新勾选确认。');
  let snapshot = null;
  consent.addEventListener('change', () => {
    snapshot = consent.checked ? fields.map(field => field.value) : null;
  });
  const invalidate = () => {
    consent.checked = false;
    snapshot = null;
  };
  for (const field of fields) {
    field.addEventListener('input', invalidate);
    field.addEventListener('change', invalidate);
  }
  return () => {
    const current = consent.checked && snapshot !== null &&
      fields.every((field, index) => field.value === snapshot[index]);
    if (!current) invalidate();
    return current;
  };
}
function download(text, name, type) {
  const url = URL.createObjectURL(new Blob([text], { type }));
  const link = node('a');
  link.href = url;
  link.download = name;
  link.click();
  URL.revokeObjectURL(url);
}
function output(parent, record, kind, valid) {
  const value = exchange(record, kind);
  const text = serializeExchange(value, 'text');
  const box = node('textarea');
  box.readOnly = true;
  box.rows = 10;
  box.value = text;
  const check = () => {
    if (!valid() || (kind === 'handoff' && Date.now() >= record.expiresAt)) throw new Error('请求已过期或状态已变');
  };
  parent.append(box, button('全选（请手工复制）', () => { check(); box.select(); }));
  parent.append(button(kind === 'result' ? '下载纯文本回执' : '下载纯文本交接卡', () => {
    check();
    download(text, kind === 'result' ? 'manual-receipt.txt' : 'manual-handoff.txt', 'text/plain;charset=utf-8');
  }), button('下载结构化 JSON', () => {
    check();
    download(serializeExchange(value), 'manual-' + kind + '.json', 'application/json;charset=utf-8');
  }));
}
const status = { draft: '待确认', handoff: '待人工提交及粘贴回答', complete: '用户已确认回答', cancelled: '已取消', archived: '已归档（恢复须重新确认）', failed: '已标记错误', expired: '已过期' };
const fresh = () => globalThis.crypto.randomUUID();
function card(record, index) {
  const panel = node('article');
  panel.className = 'panel';
  panel.append(node('h3', `${record.worker} · #${record.task} · ${record.intent} · ${record.session}`), node('p', status[record.phase]));
  panel.append(node('p', `服务: ${record.service} · CLI 兼容目标: ${record.cliTarget} · 请求: ${record.request} · 有效至: ${new Date(record.expiresAt).toISOString()}`));
  if (record.phase === 'archived' && record.request.startsWith('legacy-')) panel.append(node('p', '旧 P2 记录的 CLI 兼容标签为迁移默认值，并非历史来源。'));
  const valid = () => records[index] === record;
  const replace = next => {
    if (!valid()) throw new Error('旧记录不可操作');
    records[index] = next;
    panel.replaceWith(card(next, index));
    summarize();
  };
  if (record.phase === 'draft') {
    const text = field(panel, '待审文本', 'textarea', MAX_TEXT);
    text.value = record.question ?? '';
    const initial = text.value;
    const consent = contentConfirmation(panel, '我确认确切内容、目的（所列服务）与披露许可；我将亲自复制、粘贴、提交。', [text]);
    panel.append(button('确认并生成交接文本', () => replace(workspaceHandoff(record, text.value === initial && record.question !== undefined ? record.question : text.value, consent(), Date.now()))));
  }
  if (record.phase === 'handoff') {
    output(panel, record, 'handoff', valid);
    panel.append(node('p', '请自行核对服务及会话、手工提交原文。过期只限制此页的交接、选择及下载操作，不能撤回已显示或已复制内容。回答由你粘贴，不执行其中的命令。'));
    const worker = field(panel, '再次核对 worker');
    const task = field(panel, '再次核对任务号', 'input', 10);
    const session = field(panel, '再次核对会话标签');
    const request = field(panel, '再次核对请求号');
    const text = field(panel, '粘贴实际回答', 'textarea', MAX_TEXT);
    const consent = contentConfirmation(panel, '我已手工提交并核对同一任务/会话/请求，回答由我提供且可披露；未验证模型身份。', [worker, task, session, request, text]);
    panel.append(button('确认回答并生成回执', () => replace(workspaceAnswer(record,
      { ...exchange(record, 'handoff'), kind: 'result', worker: worker.value, task: task.value, session: session.value, request: request.value, answer: text.value }, consent(), Date.now()))));
    const imported = field(panel, '或粘贴版本化结果（纯文本/JSON）', 'textarea', MAX_EXCHANGE);
    const importedConsent = contentConfirmation(panel, '我确认导入此原样用户提供的结果（未验证身份）', [imported]);
    panel.append(button('确认导入结果', () => replace(workspaceAnswer(record, parseExchange(imported.value), importedConsent(), Date.now()))));
  }
  if (record.phase === 'complete') output(panel, record, 'result', valid);
  const confirm = checkbox(panel, '我确认下列状态操作，清除本记录正文；取消不会撤回网页上已提交、已显示或已复制的内容。');
  for (const [action, title, allowed] of [
    ['cancelled', '取消', ['draft', 'handoff']],
    ['failed', '标记错误', ['draft', 'handoff']],
    ['expired', '标记过期', ['draft', 'handoff']],
    ['archived', '归档', ['complete', 'cancelled', 'failed', 'expired']],
    ['draft', '恢复为新待确认交接', ['cancelled', 'archived', 'failed', 'expired']],
  ]) {
    if (allowed.includes(record.phase)) panel.append(button(title, () => replace(workspaceTransition(record, action, confirm.checked, Date.now(), fresh(), records))));
  }
  return panel;
}
function summarize() {
  const pending = records.filter(r => ['draft', 'handoff'].includes(r.phase)).length;
  $('session-summary').textContent = `当前工作区：${records.length} 条人工记录 · ${pending} 条待人工处理（有效期见各记录）· 真实模型会话未接入`;
}
function render() {
  summarize();
  $('records').replaceChildren(...(records.length ? records.map(card) : [node('p', '暂无实际记录')]));
}
$('create').addEventListener('click', () => attempt(() => {
  const r = workspaceDraft(records, { ...Object.fromEntries(ID_FIELDS.filter(k => k !== 'request').map(k => [k, $(k).value])), request: fresh() }, Date.now());
  records.push(r);
  $('records').append(card(r, records.length - 1));
  if (records.length === 1) render(); else summarize();
  for (const key of ['worker', 'task', 'session']) $(key).value = '';
}));
function storageAction(id, fn) {
  $(id).addEventListener('click', () => attempt(() => {
    if (!$('storage-confirm').checked) throw new Error('请先确认元数据操作');
    $('storage-confirm').checked = false;
    fn();
  }));
}
storageAction('save', () => writeManualMetadata(records));
storageAction('load', () => { records = decodeWorkspace(readManualMetadata()); render(); });
storageAction('delete', deleteManualMetadata);
const importConsent = contentConfirmation($('import-panel'), '我确认导入原样用户提供的交接卡；仍须重新确认正文。', [$('import-text')]);
$('import-card').addEventListener('click', () => attempt(() => {
  if (!importConsent()) throw new Error('需要人工确认');
  const r = workspaceImport(records, $('import-text').value, Date.now());
  records.push(r);
  if (records.length === 1) render(); else { $('records').append(card(r, records.length - 1)); summarize(); }
  $('import-text').value = '';
  // Programmatic clear also invalidates the previous consent snapshot.
  importConsent();
}));
render();
