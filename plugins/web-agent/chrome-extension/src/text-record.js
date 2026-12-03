// Detached offline review/design record contract. No transport or UI integration.
import { binding, body, MAX_RECORDS } from './manual.js';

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
