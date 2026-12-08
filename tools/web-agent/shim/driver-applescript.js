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

const navigate = `
on run argv
  set wi to item 1 of argv as integer
  set ti to item 2 of argv as integer
  set destination to item 3 of argv
  if application "Google Chrome" is not running then error number -600
  tell application "Google Chrome"
    set w to window id wi
    set URL of tab id ti of w to destination
  end tell
end run
`;

// Navigation is not permission to send: verify the actual document URL and
// visible input on the selected tab before injecting the prompt.
const inspectPage = `JSON.stringify({
  url: location.href,
  ready: document.readyState !== 'loading' && [...document.querySelectorAll(
    'rich-textarea .ql-editor[role="textbox"], rich-textarea [contenteditable="true"], .ql-editor[contenteditable="true"], [contenteditable="true"][role="textbox"], textarea, [contenteditable="true"]'
  )].some(node => node.getClientRects().length > 0 && !node.closest('[hidden], [aria-hidden="true"]') &&
    !node.disabled && !node.readOnly && node.getAttribute('aria-disabled') !== 'true'),
  login: Boolean(document.querySelector('a[href^="https://accounts.google.com/ServiceLogin"], a[href^="https://accounts.google.com/signin"]'))
})`;

export function conversationUrl(value) {
  try {
    const url = new URL(value);
    if (url.origin !== 'https://gemini.google.com' ||
        !/^\/(?:u\/\d+\/)?app\/[^/]+\/?$/.test(url.pathname)) return null;
    return url.origin + url.pathname.replace(/\/$/, '');
  } catch {
    return null;
  }
}

function appRoot(value) {
  const url = new URL(value);
  return url.origin + url.pathname.match(/^\/(?:u\/\d+\/)?app/)[0];
}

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

export async function driveGemini(prompt, { conversationUrl: target = null, run = exec } = {}) {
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
    if (!selected) {
      // AppleScript may address a different Chrome instance than the one
      // containing Gemini. Check only top-level browser executables, not helpers.
      try {
        const pattern = '^/.*Google Chrome[.]app/Contents/MacOS/Google Chrome([[:space:]]|$)';
        const {stdout} = await run('/usr/bin/pgrep', ['-af', pattern], {
          timeout: 5000, maxBuffer: 1024 * 1024,
        });
        if (stdout.trim().split('\n').filter(line => line.trim()).length > 1) {
          return {error: 'wrong-browser-instance'};
        }
      } catch {
        // pgrep exits nonzero when nothing matches; diagnostics are best effort.
      }
      return {error: 'no-tab'};
    }
    const [windowId, tabId, currentUrl] = selected;
    const fresh = target === null;
    if (!fresh && conversationUrl(target) !== target) return {error: 'page-changed'};
    const destination = fresh ? appRoot(currentUrl) : target;
    const failedNavigation = fresh ? 'new-conversation-failed' : 'page-changed';
    const evaluate = (js, activate = 'no') => call(execute, windowId, tabId, js, activate);
    const sameDestination = url => {
      try {
        const actual = new URL(url);
        return actual.origin + actual.pathname.replace(/\/$/, '') === destination;
      } catch {
        return false;
      }
    };

    try {
      // Always navigate for a new key (never send into an existing chat).
      if (fresh || !sameDestination(currentUrl)) await call(navigate, windowId, tabId, destination);
      const navigationDeadline = Math.min(Date.now() + 20000, deadline);
      let ready = false;
      while (Date.now() < navigationDeadline) {
        try {
          const page = JSON.parse(await evaluate(inspectPage, 'yes'));
          if (sameDestination(page.url) && page.ready) {
            ready = true;
            break;
          }
          if (page.login || (typeof page.url === 'string' && page.url.startsWith('https://accounts.google.com/'))) break;
        } catch (error) {
          // Chrome may temporarily refuse JS while replacing the document.
          if (['automation-denied', 'page-changed', 'timeout'].includes(normalize(error, true))) break;
        }
        await sleep(400);
      }
      if (!ready) return {error: failedNavigation};
    } catch {
      return {error: failedNavigation};
    }

    const key = '__polterBridge_' + randomUUID().replaceAll('-', '');
    const slot = 'window[' + JSON.stringify(key) + ']';
    const bootstrap = `(() => {
      // Recheck immediately before sending in case the user switched chats.
      if (location.origin + location.pathname.replace(/\\/$/, '') !== ${JSON.stringify(destination)}) return 'page-changed';
      ${slot} = {state:'pending'};
      (${runPageBridge.toString()})('send', ${JSON.stringify(prompt)})
        .then(result => { ${slot} = {state:'done', result}; },
              () => { ${slot} = {state:'done', result:{error:'driver-error'}}; });
      return 'started';
    })()`;
    if (await evaluate(bootstrap, 'yes') !== 'started') return { error: failedNavigation };
    let observedConversation = fresh ? null : target;
    while (Date.now() < deadline) {
      await sleep(400);
      const state = JSON.parse(await evaluate(`JSON.stringify({state: ${slot} ?? null, url: location.href})`));
      if (!state.state) return { error: 'page-changed' };
      const url = conversationUrl(state.url);
      // Only a new chat may transition from the app root to its own ID.
      if (observedConversation ? url !== observedConversation
        : !sameDestination(state.url) && (!url || appRoot(url) !== destination)) return {error: 'page-changed'};
      if (url) observedConversation = url;
      if (state.state.state === 'done') {
        // Do not turn a successful answer into an error if cleanup fails.
        await evaluate(`delete ${slot}`).catch(() => {});
        const result = state.state.result;
        if (result?.error) {
          if (fresh && ['not-logged-in', 'no-input'].includes(result.error)) return {error: failedNavigation};
          return result;
        }
        if (!url) return {error: failedNavigation};
        return {...result, conversationUrl: url};
      }
    }
    return { error: 'timeout' };
  } catch (error) {
    return { error: normalize(error, Boolean(selected)) };
  }
}
