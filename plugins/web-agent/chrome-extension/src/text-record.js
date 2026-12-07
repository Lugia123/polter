// Offline text record contract and manual workspace exchange; no transport.
import { binding, body, MAX_RECORDS, decode as decodeLegacy } from './manual.js';

export const SERVICE_IDS = Object.freeze(['gemini-web']); // Explicit metadata-only additions.
export const CLI_TARGETS = Object.freeze(['claude-code', 'codex', 'opencode']);
const identity = ['service', 'cliTarget', 'worker', 'task', 'intent', 'session', 'request'];
const phases = ['draft', 'complete', 'cancelled', 'failed'];
const reasons = ['invalid_result', 'unavailable', 'other'];

function require(condition, message) {
  if (!condition) throw new Error(message);
}

// Require exactly the named own data properties, never invoke getters.
function exact(value, fields) {
  require(value && Object.getPrototypeOf(value) === Object.prototype, 'invalid fields');
  const keys = Reflect.ownKeys(value);
  require(keys.length === fields.length && fields.every(key => {
    const descriptor = Object.getOwnPropertyDescriptor(value, key);
    return descriptor && descriptor.enumerable && Object.hasOwn(descriptor, 'value');
  }), 'invalid fields');
}
function validateIdentity(value) {
  binding(value);
  require(SERVICE_IDS.includes(value.service), 'unknown service');
  require(CLI_TARGETS.includes(value.cliTarget), 'unknown CLI target');
  require(typeof value.request === 'string' && /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/.test(value.request), 'invalid request');
}
function time(value) {
  require(Number.isSafeInteger(value) && value >= 0, 'invalid time');
}
function validateRecords(records) {
  require(Array.isArray(records) && records.length <= MAX_RECORDS, 'record limit');
  require(Object.getPrototypeOf(records) === Array.prototype &&
    Reflect.ownKeys(records).length === records.length + 1, 'invalid record list');
  const seen = new Set();
  for (let i = 0; i < records.length; i++) {
    const descriptor = Object.getOwnPropertyDescriptor(records, String(i));
    require(descriptor && Object.hasOwn(descriptor, 'value'), 'invalid record list');
    const record = descriptor.value;
    exact(record, [...identity, 'phase', 'createdAt', 'updatedAt', 'reason']);
    validateIdentity(record);
    time(record.createdAt);
    time(record.updatedAt);
    require(record.updatedAt >= record.createdAt && phases.includes(record.phase), 'invalid state');
    require(record.phase === 'failed' ? reasons.includes(record.reason) : record.reason === null, 'invalid reason');
    require(!seen.has(record.request), 'duplicate request');
    seen.add(record.request);
  }
}

// Input bodies are validated, then discarded. The returned list contains metadata only.
// A draft is a local record, not a queued or submitted request.
export function recordDraft(records, input, now) {
  validateRecords(records);
  exact(input, [...identity, 'text']);
  validateIdentity(input);
  body(input.text);
  time(now);
  require(records.length < MAX_RECORDS, 'record limit');
  require(!records.some(r => r.request === input.request), 'duplicate request');
  const { text, ...metadata } = input;
  return [...records, { ...metadata, phase: 'draft', createdAt: now, updatedAt: now, reason: null }];
}

// Explicit caller-supplied outcome only. A completed record does not attest provenance.
export function recordOutcome(records, input, now) {
  validateRecords(records);
  // Inspect the discriminator without evaluating accessors.
  const phase = Object.getOwnPropertyDescriptor(input ?? {}, 'phase')?.value;
  require(['complete', 'cancelled', 'failed'].includes(phase), 'invalid outcome');
  exact(input, [...identity, 'phase', ...(phase === 'complete' ? ['text'] : phase === 'failed' ? ['reason'] : [])]);
  validateIdentity(input);
  time(now);
  const index = records.findIndex(r => r.request === input.request);
  require(index !== -1 && identity.every(key => records[index][key] === input[key]), 'identity mismatch');
  const previous = records[index];
  require(previous.phase === 'draft' && now >= previous.updatedAt, 'invalid transition');
  if (phase === 'complete') body(input.text);
  if (phase === 'failed') require(reasons.includes(input.reason), 'invalid reason');
  return records.map((record, i) => i === index
    ? { ...previous, phase, updatedAt: now, reason: phase === 'failed' ? input.reason : null }
    : record);
}

// Versioned neutral exchange envelope. No provider wire format or transport.
// The text framing is a length-independent JSON string per field: newlines,
// delimiters and Unicode in the original body survive without interpretation.
export const EXCHANGE_VERSION = 1;
export const TTL = 30 * 60 * 1000;
export const MAX_EXCHANGE = 400000;
export const ID_FIELDS = Object.freeze(identity.slice());
const envelopeFields = ['version', 'kind', 'source', ...identity, 'createdAt', 'expiresAt', 'question'];
function envelope(value) {
  const result = Object.getOwnPropertyDescriptor(value ?? {}, 'kind')?.value === 'result';
  exact(value, [...envelopeFields, ...(result ? ['answer'] : [])]);
  require(value.version === EXCHANGE_VERSION && ['handoff', 'result'].includes(value.kind) &&
    value.source === 'user-provided', 'invalid exchange version/kind/source');
  validateIdentity(value);
  time(value.createdAt);
  time(value.expiresAt);
  require(value.expiresAt <= 8640000000000000 && value.expiresAt - value.createdAt === TTL, 'invalid expiry');
  body(value.question);
  if (result) body(value.answer);
  return Object.fromEntries([...envelopeFields, ...(result ? ['answer'] : [])].map(k => [k, value[k]]));
}
export function exchange(record, kind) {
  require(kind === 'handoff' ? record.phase === 'handoff' : kind === 'result' && record.phase === 'complete', 'invalid exchange state');
  return envelope({
    version: EXCHANGE_VERSION, kind, source: 'user-provided',
    ...Object.fromEntries(identity.map(k => [k, record[k]])),
    createdAt: record.createdAt, expiresAt: record.expiresAt, question: record.question,
    ...(kind === 'result' ? { answer: record.answer } : {}),
  });
}
export function serializeExchange(value, format = 'json') {
  const canonical = envelope(value);
  require(['json', 'text'].includes(format), 'invalid format');
  return format === 'json' ? JSON.stringify(canonical, null, 2) :
    'POLTER TEXT 1\n' + Object.entries(canonical).map(([k,v]) => k + ': ' + JSON.stringify(v)).join('\n');
}
export function parseExchange(raw) {
  require(typeof raw === 'string' && raw.length <= MAX_EXCHANGE, 'exchange limit');
  // Accept LF or CRLF framing; escaped CR/LF inside body strings stays exact.
  if (raw.startsWith('POLTER TEXT 1\r\n')) raw = raw.replaceAll('\r\n', '\n');
  if (!raw.startsWith('POLTER TEXT 1\n')) {
    // JSON.parse silently drops duplicate keys; reject them at this flat schema boundary.
    const parsed = envelope(JSON.parse(raw));
    const keys = [...raw.matchAll(/"(?:[^"\\]|\\.)*"/g)].filter(m => /^\s*:/.test(raw.slice(m.index + m[0].length))).map(m => JSON.parse(m[0]));
    require(new Set(keys).size === keys.length, 'duplicate field');
    return parsed;
  }
  const value = {};
  for (const line of raw.slice('POLTER TEXT 1\n'.length).split('\n')) {
    const i = line.indexOf(': ');
    const key = line.slice(0, i);
    require(i > 0 && [...envelopeFields, 'answer'].includes(key) && !Object.hasOwn(value,key), 'invalid fields');
    value[key] = JSON.parse(line.slice(i + 2));
  }
  return envelope(value);
}
const metadataFields = [...identity, 'phase', 'createdAt', 'expiresAt', 'reason'];
const workspacePhases = ['draft', 'handoff', 'complete', 'cancelled', 'archived', 'failed', 'expired'];
function metadata(record) {
  return Object.fromEntries(metadataFields.map(k => [k, record[k]]));
}
function unique(records, candidate) {
  require(records.length < MAX_RECORDS, '最多 20 条记录');
  require(!records.some(r => r.request === candidate.request ||
    (r.worker === candidate.worker && r.task === candidate.task && r.session === candidate.session)), '重复请求或会话');
}
export function workspaceDraft(records, fields, now) {
  exact(fields, identity);
  validateIdentity(fields);
  time(now);
  require(now + TTL <= 8640000000000000, 'invalid expiry');
  unique(records, fields);
  return { ...fields, phase: 'draft', createdAt: now, expiresAt: now + TTL, reason: null };
}
export function workspaceImport(records, raw, now) {
  const value = parseExchange(raw);
  require(value.kind === 'handoff', '仅可导入交接卡');
  require(value.createdAt <= now && now < value.expiresAt, '交接已过期或时间无效');
  const draft = workspaceDraft(records, Object.fromEntries(identity.map(k => [k, value[k]])), value.createdAt);
  return { ...draft, question: value.question };
}
function active(record, now) {
  require(now >= record.createdAt && now < record.expiresAt, '请求已过期或时间无效');
}
export function workspaceHandoff(record, text, consent, now) {
  require(consent === true, '需要人工确认');
  require(record.phase === 'draft', '当前状态不可交接');
  active(record, now);
  recordDraft([], { ...Object.fromEntries(identity.map(k => [k, record[k]])), text }, now);
  return { ...record, phase: 'handoff', question: body(text) };
}
export function workspaceAnswer(record, value, consent, now) {
  require(consent === true, '需要人工确认');
  require(record.phase === 'handoff', '当前状态不可接收回答');
  active(record, now);
  const incoming = envelope(value);
  require(incoming.kind === 'result', '需要结果回执');
  require(identity.every(k => record[k] === incoming[k]) &&
    incoming.createdAt === record.createdAt && incoming.expiresAt === record.expiresAt &&
    incoming.question === record.question, '请求、正文或会话不匹配');
  const id = Object.fromEntries(identity.map(k => [k, record[k]]));
  recordOutcome(recordDraft([], { ...id, text: record.question }, record.createdAt),
    { ...id, phase: 'complete', text: incoming.answer }, now);
  return { ...record, phase: 'complete', answer: incoming.answer };
}
export function workspaceTransition(record, action, consent, now, request, records) {
  require(consent === true, '需要人工确认');
  if (action === 'draft') {
    require(['cancelled', 'archived', 'expired', 'failed'].includes(record.phase), '状态转换不合法');
    require(request !== record.request, '必须使用新请求');
    require(Array.isArray(records) && records.includes(record), '恢复需要当前工作区记录');
    return workspaceDraft(records.filter(r => r !== record), { ...Object.fromEntries(identity.map(k => [k, record[k]])), request }, now);
  }
  require((['cancelled', 'failed', 'expired'].includes(action) && ['draft', 'handoff'].includes(record.phase)) ||
    (action === 'archived' && ['complete', 'cancelled', 'failed', 'expired'].includes(record.phase)), '状态转换不合法');
  if (action === 'expired') require(now >= record.expiresAt, '尚未过期');
  return { ...metadata(record), phase: action, reason: action === 'failed' ? 'other' : null };
}
export function encodeWorkspace(records) {
  require(records.length <= MAX_RECORDS, 'record limit');
  return JSON.stringify({ version: EXCHANGE_VERSION, records: records.map(metadata) });
}
export function decodeWorkspace(raw) {
  if (raw === null) return [];
  require(typeof raw === 'string' && raw.length <= 40000, '存储超限');
  const v = JSON.parse(raw);
  // P2 v1 metadata migration: never reuse a legacy confirmation.
  // P2 had no CLI label; this compatibility default is not historical provenance.
  if (Array.isArray(v)) {
    const old = decodeLegacy(raw);
    return old.map((r, i) => ({ ...workspaceDraft([], {
      ...binding(r), service: SERVICE_IDS[0], cliTarget: CLI_TARGETS[0], request: 'legacy-' + i,
    }, 0), phase: 'archived' }));
  }
  exact(v, ['version', 'records']);
  require(v.version === EXCHANGE_VERSION && Array.isArray(v.records) && v.records.length <= MAX_RECORDS, 'invalid metadata');
  const result = [];
  for (const r of v.records) {
    exact(r, metadataFields);
    validateIdentity(r);
    time(r.createdAt);
    time(r.expiresAt);
    require(r.expiresAt <= 8640000000000000 && r.expiresAt - r.createdAt === TTL && workspacePhases.includes(r.phase) &&
      (r.phase === 'failed' ? r.reason === 'other' : r.reason === null), 'invalid metadata');
    unique(result, r);
    result.push({ ...r, phase: 'archived', reason: null });
  }
  return result;
}
