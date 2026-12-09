// Host-initiated, one-shot diagnostic. The only input is a canonical UUID;
// no URL, query, command, path or message payload may be supplied by the caller.
import { PROBE_STATE } from './probe.js';

export function requestID(fragment) {
  if (typeof fragment !== "string") return null;
  const parsed = fragment.match(/^#request=([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/);
  return parsed?.[0] === fragment ? parsed[1] : null;
}

export function validVersion(version) {
  return typeof version === 'string' && version.trim() === version && /^(?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){0,3}$/.test(version)
    && version.split('.').every(part => Number(part) <= 65535);
}

export async function diagnoseHostRequest({ fragment, identityMatches, extensionVersion, probe, reply }) {
  const id = requestID(fragment);
  if (!id || !identityMatches()) return false;
  const version = extensionVersion();
  if (!validVersion(version)) return false;
  // Publish extension responsiveness immediately, independently of the
  // native host's response. Re-opening a result or progress fragment does
  // not replay a probe.
  reply(`#result=${id}:probing:${version}`);
  let state;
  try {
    state = (await probe())?.state;
  } catch {
    state = PROBE_STATE.UNAVAILABLE;
  }
  if (![PROBE_STATE.READY, PROBE_STATE.NOT_CONNECTED, PROBE_STATE.INCOMPATIBLE, PROBE_STATE.UNAVAILABLE].includes(state)) {
    state = PROBE_STATE.UNAVAILABLE;
  }
  reply(`#result=${id}:${state}:${version}`);
  return true;
}
