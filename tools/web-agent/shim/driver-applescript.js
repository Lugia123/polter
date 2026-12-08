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

const createTab = `
on run argv
  set wi to item 1 of argv as integer
  set destination to item 2 of argv
  if application "Google Chrome" is not running then error number -600
  tell application "Google Chrome"
    set w to window id wi
    set madeTab to make new tab at end of tabs of w with properties {URL:destination}
    return (id of madeTab) as text
  end tell
end run
`;

// Check the private document marker immediately before closing the precise ID.
// A reloaded/navigated, moved or replaced tab is left alone rather than guessed.
const closeOwnedTab = `
on run argv
  set wi to item 1 of argv as integer
  set ti to item 2 of argv as integer
  set proof to item 3 of argv
  if application "Google Chrome" is not running then return "lost"
  tell application "Google Chrome"
    set w to window id wi
    set t to tab id ti of w
    tell t to set verified to execute javascript proof
    if verified is not "owned" then return "lost"
    close t
    return "closed"
  end tell
end run
`;

// Navigation is not permission to send: verify the actual document URL and
// visible input on the selected tab before injecting the prompt.
const answerSelector = 'model-response, message-content, [data-message-author-role="assistant"], .model-response-text';
const userSelector = 'user-query, user-query-content, [data-message-author-role="user"]';
const inspectPage = `JSON.stringify({
  url: location.href,
  owner: window.__polterShimOwner ?? null,
  answers: document.querySelectorAll(${JSON.stringify(answerSelector)}).length,
  users: document.querySelectorAll(${JSON.stringify(userSelector)}).length,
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

function tabRows(rows) {
  return rows.split('\n').map(row => row.split(FIELD_SEPARATOR)).filter(row =>
    row.length === 3 && /^\d+$/.test(row[0]) && /^\d+$/.test(row[1]));
}

export function sameTab(a, b) {
  return Boolean(a && b && a.windowId === b.windowId && a.tabId === b.tabId);
}

export function validTab(tab) {
  return Boolean(tab && typeof tab.windowId === 'string' && /^\d+$/.test(tab.windowId) &&
    typeof tab.tabId === 'string' && /^\d+$/.test(tab.tabId) &&
    typeof tab.conversationUrl === 'string' && conversationUrl(tab.conversationUrl) === tab.conversationUrl);
}

// Each shim instance owns its own set of tab identities. Nothing supplied by
// an HTTP client is ever accepted as an owned tab.
export function createGeminiDriver({run = exec, wait = sleep} = {}) {
  const owned = new Map();
  const call = async (deadline, script, ...args) => {
    const timeout = Math.min(10000, deadline - Date.now());
    if (timeout <= 0) throw Object.assign(new Error('deadline'), {code:'ETIMEDOUT'});
    const {stdout} = await run('/usr/bin/osascript', ['-e', script, ...args], {
      timeout, maxBuffer: 1024 * 1024,
    });
    return stdout.trim();
  };

  async function drive(prompt, {tab: target = null} = {}) {
    const deadline = Date.now() + 150000;
    const invoke = (script, ...args) => call(deadline, script, ...args);
    const fresh = target === null;
    let selected, marker, destination;
    const fail = step => {
      console.warn(`[gemini-shim] ${fresh ? 'new conversation failed' : 'owned tab lost'}: ${step}`);
      return {error:fresh ? 'new-conversation-failed' : 'tab-lost'};
    };
    try {
      const rows = tabRows(await invoke(enumerate));
      if (!fresh) {
        const entry = owned.get(target.tabId);
        if (!entry || !sameTab(entry.tab, target) || entry.tab.conversationUrl !== target.conversationUrl) return fail('not owned');
        selected = rows.find(row => row[0] === target.windowId && row[1] === target.tabId);
        if (!selected || conversationUrl(selected[2]) !== target.conversationUrl) return fail('tab missing or URL changed');
        marker = entry.marker;
        destination = target.conversationUrl;
      } else {
        const anchor = rows.find(row => isGeminiApp(row[2]));
        if (!anchor) {
          // AppleScript may address a second Chrome instance. Diagnostic only.
          try {
            const pattern = '^/.*Google Chrome[.]app/Contents/MacOS/Google Chrome([[:space:]]|$)';
            const {stdout} = await run('/usr/bin/pgrep', ['-af', pattern], {
              timeout: 5000, maxBuffer: 1024 * 1024,
            });
            if (stdout.trim().split('\n').filter(line => line.trim()).length > 1) return {error:'wrong-browser-instance'};
          } catch {}
          return {error:'no-tab'};
        }
        destination = appRoot(anchor[2]);
        // Snapshot every existing tab ID, including non-Gemini tabs. Never
        // allow an existing tab to become ours, even if Chrome returns its ID.
        const originalIds = new Set(rows.map(row => row[1]));
        let newId;
        try {
          newId = await invoke(createTab, anchor[0], destination);
        } catch {
          return fail('create tab');
        }
        if (!/^\d+$/.test(newId) || originalIds.has(newId) || owned.has(newId)) return fail('created tab ID is not new');
        selected = [anchor[0], newId];
        marker = randomUUID();
      }

      const [windowId, tabId] = selected;
      const evaluate = (js, activate = 'no') => invoke(execute, windowId, tabId, js, activate);
      const sameDestination = url => {
        try {
          const actual = new URL(url);
          return actual.origin + actual.pathname.replace(/\/$/, '') === destination;
        } catch {
          return false;
        }
      };

      // The only target is the captured ID, never the active tab or anchor.
      const navigationDeadline = Math.min(Date.now() + 20000, deadline);
      let ready = false;
      for (let attempt = 0; attempt < 50 && Date.now() < navigationDeadline; attempt++) {
        try {
          const page = JSON.parse(await evaluate(inspectPage, 'yes'));
          if (page.ready) {
            if (!sameDestination(page.url)) return fail('unexpected page URL');
            if (fresh && (page.answers !== 0 || page.users !== 0)) {
              return fail(`new tab not empty: ${page.answers ?? 'unknown'} existing answer nodes, ${page.users ?? 'unknown'} existing user nodes`);
            }
            if (!fresh && page.owner !== marker) return fail('ownership marker missing');
            ready = true;
            break;
          }
          if (page.login || (typeof page.url === 'string' && page.url.startsWith('https://accounts.google.com/'))) break;
        } catch (error) {
          // Chrome may temporarily refuse JS while replacing the document.
          if (['automation-denied', 'page-changed', 'timeout'].includes(normalize(error, true))) break;
        }
        await wait(400);
      }
      if (!ready) return fail('tab did not reach a ready page');

      const key = '__polterBridge_' + randomUUID().replaceAll('-', '');
      const slot = 'window[' + JSON.stringify(key) + ']';
      const bootstrap = `(() => {
        if (location.origin + location.pathname.replace(/\\/$/, '') !== ${JSON.stringify(destination)}) return 'page-changed';
        if (${fresh}) {
          if (document.querySelectorAll(${JSON.stringify(answerSelector)}).length !== 0 ||
              document.querySelectorAll(${JSON.stringify(userSelector)}).length !== 0) return 'not-empty';
          window.__polterShimOwner = ${JSON.stringify(marker)};
        } else if (window.__polterShimOwner !== ${JSON.stringify(marker)}) return 'tab-lost';
        ${slot} = {state:'pending'};
        (${runPageBridge.toString()})('send', ${JSON.stringify(prompt)})
          .then(result => { ${slot} = {state:'done', result}; },
                () => { ${slot} = {state:'done', result:{error:'driver-error'}}; });
        return 'started';
      })()`;
      const started = await evaluate(bootstrap, 'yes');
      if (started !== 'started') return fail(started === 'not-empty' ? 'pre-send recheck not empty' : 'pre-send tab or URL changed');
      let observedConversation = fresh ? null : destination;
      while (Date.now() < deadline) {
        await wait(400);
        const state = JSON.parse(await evaluate(`JSON.stringify({state: ${slot} ?? null, url: location.href, owner: window.__polterShimOwner ?? null})`));
        if (!state.state || state.owner !== marker) return fail('document lost while waiting');
        const url = conversationUrl(state.url);
        if (observedConversation ? url !== observedConversation
          : !sameDestination(state.url) && (!url || appRoot(url) !== destination)) return fail('conversation URL changed');
        if (url) observedConversation = url;
        if (state.state.state === 'done') {
          await evaluate(`delete ${slot}`).catch(() => {});
          const result = state.state.result;
          if (result?.error) {
            if (fresh && ['not-logged-in', 'no-input'].includes(result.error)) return fail(result.error);
            return result;
          }
          if (!url || typeof result?.text !== 'string') return fail('missing conversation URL or answer');
          const tab = {windowId, tabId, conversationUrl:url};
          owned.set(tabId, {tab, marker});
          return {...result, tab};
        }
      }
      return {error:'timeout'};
    } catch (error) {
      const code = normalize(error, Boolean(selected));
      if (code === 'page-changed' || (!fresh && code === 'no-tab')) return fail('tab disappeared');
      return {error:code};
    }
  }

  drive.closeTab = async tab => {
    const entry = owned.get(tab?.tabId);
    if (!entry || !sameTab(entry.tab, tab) || entry.tab.conversationUrl !== tab.conversationUrl) return false;
    owned.delete(tab.tabId);
    const proof = `(() => location.origin + location.pathname.replace(/\\/$/, '') === ${JSON.stringify(tab.conversationUrl)} &&
      window.__polterShimOwner === ${JSON.stringify(entry.marker)} ? 'owned' : 'lost')()`;
    try {
      return await call(Date.now() + 10000, closeOwnedTab, tab.windowId, tab.tabId, proof) === 'closed';
    } catch {
      return false;
    }
  };
  return drive;
}
