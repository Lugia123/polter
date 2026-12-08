import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { setTimeout as sleep } from 'node:timers/promises';
import { randomUUID } from 'node:crypto';
import { runPageBridge } from '../../../plugins/web-agent/chrome-extension/src/page-bridge.js';

const exec = promisify(execFile);
const FIELD_SEPARATOR_CODE = 9;
const FIELD_SEPARATOR = String.fromCharCode(FIELD_SEPARATOR_CODE);

// Fixed AppleScript source; dynamic values go through argv, never a shell.
const enumerate = `
if application "Google Chrome" is not running then return ""
set rows to ""
set fieldSeparator to ASCII character ${FIELD_SEPARATOR_CODE}
tell application "Google Chrome"
  repeat with w in windows
    set wi to id of w
    repeat with t in tabs of w
      set rows to rows & wi & fieldSeparator & (id of t) & fieldSeparator & (URL of t) & linefeed
    end repeat
  end repeat
end tell
return rows
`;

const execute = `
on run argv
  set wi to item 1 of argv as integer
  set ti to item 2 of argv as integer
  set js to item 3 of argv
  set activateTab to ((item 4 of argv) is "yes")
  if application "Google Chrome" is not running then error number -600
  tell application "Google Chrome"
    set w to window id wi
    if activateTab then
      repeat with i from 1 to count of tabs of w
        if id of tab i of w is ti then
          set active tab index of w to i
          exit repeat
        end if
      end repeat
      set index of w to 1
      activate
    end if
    tell tab id ti of w to return execute javascript js
  end tell
end run
`;

export function isGeminiApp(value) {
  try {
    const url = new URL(value);
    return url.origin === 'https://gemini.google.com' && /^\/(?:u\/\d+\/)?app(?:\/|$)/.test(url.pathname);
  } catch {
    return false;
  }
}

function normalize(error, selected) {
  if (error.killed || error.code === 'ETIMEDOUT') return 'timeout';
  const detail = String(error.stderr ?? '');
  if (detail.includes('-1743')) return 'automation-denied';
  if (detail.includes('-1728') || detail.includes('-600')) return selected ? 'page-changed' : 'no-tab';
  return 'driver-error';
}

export async function driveGemini(prompt, { run = exec } = {}) {
  const deadline = Date.now() + 150000;
  const call = async (script, ...args) => {
    const timeout = Math.min(10000, deadline - Date.now());
    if (timeout <= 0) throw Object.assign(new Error('deadline'), { code: 'ETIMEDOUT' });
    const { stdout } = await run('/usr/bin/osascript', ['-e', script, ...args], {
      timeout, maxBuffer: 1024 * 1024,
    });
    return stdout.trim();
  };
  let selected;
  try {
    const rows = await call(enumerate);
    selected = rows.split('\n').map(row => row.split(FIELD_SEPARATOR)).find(row =>
      row.length === 3 && /^\d+$/.test(row[0]) && /^\d+$/.test(row[1]) && isGeminiApp(row[2]));
    if (!selected) return { error: 'no-tab' };
    const [windowId, tabId] = selected;
    const key = '__polterBridge_' + randomUUID().replaceAll('-', '');
    const slot = 'window[' + JSON.stringify(key) + ']';
    const bootstrap = `(() => {
      if (location.origin !== 'https://gemini.google.com' ||
          !/^\\/(?:u\\/\\d+\\/)?app(?:\\/|$)/.test(location.pathname)) return 'page-changed';
      ${slot} = {state:'pending'};
      (${runPageBridge.toString()})('send', ${JSON.stringify(prompt)})
        .then(result => { ${slot} = {state:'done', result}; },
              () => { ${slot} = {state:'done', result:{error:'driver-error'}}; });
      return 'started';
    })()`;
    const evaluate = (js, activate = 'no') => call(execute, windowId, tabId, js, activate);
    if (await evaluate(bootstrap, 'yes') !== 'started') return { error: 'page-changed' };
    while (Date.now() < deadline) {
      await sleep(400);
      const state = JSON.parse(await evaluate(`JSON.stringify(${slot} ?? null)`));
      if (!state) return { error: 'page-changed' };
      if (state.state === 'done') {
        // Do not turn a successful answer into an error if cleanup fails.
        await evaluate(`delete ${slot}`).catch(() => {});
        return state.result;
      }
    }
    return { error: 'timeout' };
  } catch (error) {
    return { error: normalize(error, Boolean(selected)) };
  }
}
