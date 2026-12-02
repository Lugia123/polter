import { create, handoff, answer, transition, handoffText, receipt, decode, MAX_TEXT } from '../src/manual.js';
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
function output(parent, text, download = false) {
  const box = node('textarea');
  box.readOnly = true;
  box.rows = 10;
  box.value = text;
  parent.append(box, button('全选（请手工复制）', () => box.select()));
  if (download) parent.append(button('下载纯文本回执', () => {
    const url = URL.createObjectURL(new Blob([text], { type: 'text/plain;charset=utf-8' }));
    const link = node('a');
    link.href = url;
    link.download = 'manual-receipt.txt';
    link.click();
    URL.revokeObjectURL(url);
  }));
}
const status = { draft: '待确认', handoff: '待人工提交及粘贴回答', complete: '用户已确认回答', cancelled: '已取消', archived: '已归档（恢复须重新确认）' };
function card(record, index) {
  const panel = node('article');
  panel.className = 'panel';
  panel.append(node('h3', `${record.worker} · #${record.task} · ${record.intent} · ${record.session}`), node('p', status[record.phase]));
  const replace = next => {
    records[index] = next;
    panel.replaceWith(card(next, index));
  };
  if (record.phase === 'draft') {
    const text = field(panel, '待审文本', 'textarea', MAX_TEXT);
    const consent = contentConfirmation(panel, '我确认确切内容、目的（官方 Gemini 网页）与披露许可；我将亲自复制、粘贴、提交。', [text]);
    panel.append(button('确认并生成交接文本', () => replace(handoff(record, text.value, consent()))));
  }
  if (record.phase === 'handoff') {
    output(panel, handoffText(record));
    panel.append(node('p', '请自行打开官方 Gemini 网页、核对会话、手动提交。回答由你粘贴，不执行其中的命令。'));
    const worker = field(panel, '再次核对 worker');
    const task = field(panel, '再次核对任务号', 'input', 10);
    const session = field(panel, '再次核对会话标签');
    const text = field(panel, '粘贴实际回答', 'textarea', MAX_TEXT);
    const consent = contentConfirmation(panel, '我已手工提交并核对同一任务/会话，回答由我提供且可披露；未验证模型身份。', [worker, task, session, text]);
    panel.append(button('确认回答并生成回执', () => replace(answer(record, { worker: worker.value, task: task.value, session: session.value }, text.value, consent()))));
  }
  if (record.phase === 'complete') output(panel, receipt(record), true);
  const confirm = checkbox(panel, '我确认下列状态操作，清除本记录正文；取消不会撤回网页上已提交的内容。');
  for (const [action, title] of [['cancelled', '取消'], ['archived', '归档'], ['draft', '恢复为新待确认交接']]) {
    const allowed = action === 'cancelled' ? ['draft', 'handoff'] : action === 'archived' ? ['complete', 'cancelled'] : ['cancelled', 'archived'];
    if (allowed.includes(record.phase)) panel.append(button(title, () => replace(transition(record, action, confirm.checked))));
  }
  return panel;
}
function render() {
  $('records').replaceChildren(...(records.length ? records.map(card) : [node('p', '暂无实际记录')]));
}
$('create').addEventListener('click', () => attempt(() => {
  const r = create(records, Object.fromEntries(['worker', 'task', 'intent', 'session'].map(k => [k, $(k).value])));
  records.push(r);
  $('records').append(card(r, records.length - 1));
  if (records.length === 1) render();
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
storageAction('load', () => { records = decode(readManualMetadata()); render(); });
storageAction('delete', deleteManualMetadata);
render();
