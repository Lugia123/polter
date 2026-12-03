// Local human attestations only. No browser, model or Polter identity claims.
export const MAX_RECORDS = 20;
export const MAX_TEXT = 32000;
const phases = ['draft', 'handoff', 'complete', 'cancelled', 'archived'];
const label = /^[\p{L}\p{N}][\p{L}\p{N}._-]{0,63}$/u;
function require(condition, message) {
  if (!condition) throw new Error(message);
}
export function binding({ worker, task, intent, session }) {
  require(typeof worker === 'string' && label.test(worker), 'worker 标识不合法');
  require(typeof task === 'string' && /^[1-9][0-9]{0,9}$/.test(task), '任务号不合法');
  require(intent === '审核' || intent === '设计', '请选择审核或设计');
  require(typeof session === 'string' && label.test(session), '会话标签不合法');
  return { worker, task, intent, session };
}
export function body(value) {
  require(typeof value === 'string' && value.trim() && value.length <= MAX_TEXT &&
    !/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]/u.test(value), '正文为空、超限或含控制字符');
  return value;
}
function confirmed(value) {
  require(value === true, '需要人工确认');
}
export function create(records, fields) {
  const b = binding(fields);
  require(records.length < MAX_RECORDS, '最多 20 条记录');
  require(!records.some(r => r.worker === b.worker && r.task === b.task && r.session === b.session), '此 worker/任务/会话已存在');
  return { ...b, phase: 'draft' };
}
export function handoff(record, text, consent) {
  require(record.phase === 'draft', '当前状态不可交接');
  confirmed(consent);
  return { ...record, phase: 'handoff', question: body(text) };
}
export function answer(record, fields, text, consent) {
  require(record.phase === 'handoff', '当前状态不可接收回答');
  confirmed(consent);
  require(fields.worker === record.worker && fields.task === record.task && fields.session === record.session, 'worker/任务/会话不匹配');
  return { ...record, phase: 'complete', answer: body(text) };
}
export function transition(record, action, consent) {
  confirmed(consent);
  require(
    (action === 'cancelled' && ['draft', 'handoff'].includes(record.phase)) ||
    (action === 'archived' && ['complete', 'cancelled'].includes(record.phase)) ||
    (action === 'draft' && ['cancelled', 'archived'].includes(record.phase)),
    '状态转换不合法');
  return { ...binding(record), phase: action };
}
function header(record) {
  return `worker: ${record.worker}\n任务: ${record.task}\n意图: ${record.intent}\n会话: ${record.session}`;
}
export function handoffText(record) {
  require(record.phase === 'handoff', '尚未确认交接');
  return `人工交接 · 用户提供内容\n${header(record)}\n\n${record.question}`;
}
export function receipt(record) {
  require(record.phase === 'complete', '尚无已确认回答');
  return `人工回执 · 用户粘贴并确认，未验证模型身份\n${header(record)}\n\n待审文本：\n${record.question}\n\n用户提供的回答：\n${record.answer}`;
}
// Only metadata is serialized; restored active/complete records cannot replay bodies.
export function encode(records) {
  require(records.length <= MAX_RECORDS, '记录超限');
  return JSON.stringify(records.map(r => {
    require(phases.includes(r.phase), '无效状态');
    return { ...binding(r), phase: r.phase };
  }));
}
export function decode(raw) {
  if (raw === null) return [];
  require(typeof raw === 'string' && raw.length <= 20000, '存储超限');
  const values = JSON.parse(raw);
  require(Array.isArray(values) && values.length <= MAX_RECORDS, '无效记录列表');
  const records = [];
  for (const value of values) {
    require(value && Object.keys(value).length === 5 && phases.includes(value.phase), '无效元数据');
    const r = create(records, value);
    // Prior confirmation cannot be reused without the original body.
    r.phase = value.phase === 'draft' ? 'draft' : value.phase === 'cancelled' ? 'cancelled' : 'archived';
    records.push(r);
  }
  return records;
}
