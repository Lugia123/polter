import { encodeWorkspace as encodeManualMetadata } from './text-record.js';

// Manual workspace never stores bodies.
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
