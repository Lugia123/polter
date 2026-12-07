import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { setPageMarker, markSelectedTab, bindPageMarker } from '../../../plugins/web-agent/chrome-extension/src/page-marker.js';

function fixture(origin = 'https://gemini.google.com', protocol = 'https:') {
  const nodes = [];
  const navigation = new EventTarget();
  const page = new EventTarget();
  const context = vm.createContext({
    location: { origin, protocol },
    navigation,
    addEventListener: page.addEventListener.bind(page),
    removeEventListener: page.removeEventListener.bind(page),
    document: {
      body: { append(node) { nodes.push(node); node.isConnected = true; } },
      createElement(tag) {
        return {
          tag, style: {}, isConnected: false,
          attachShadow(options) {
            this.shadowMode = options.mode;
            return { append: label => { this.label = label; } };
          },
          remove() { nodes.splice(nodes.indexOf(this), 1); this.isConnected = false; },
        };
      },
    },
  });
  const invoke = show => vm.runInContext('(' + setPageMarker.toString() + ')(' + show + ')', context);
  return { nodes, navigation, page, invoke, context };
}

test('marker fixed label, isolated styling, idempotent show/remove', () => {
  const { nodes, invoke } = fixture();
  // Unrelated existing content, including a coincident ID, must be untouched.
  const existing = Object.freeze({ id: 'polter-web-agent-page-marker', textContent: 'synthetic existing content' });
  nodes.push(existing);
  assert.equal(invoke(true), 'shown');
  const marker = nodes[1];
  assert.equal(invoke(true), 'shown');
  assert.deepEqual(nodes, [existing, marker]);
  assert.equal(marker.label.textContent, 'Polter Web Agent · 本页已标记，模型尚未接入');
  assert.equal(marker.shadowMode, 'closed');
  assert.match(marker.style.cssText, /pointer-events:none/);
  assert.match(marker.style.cssText, /top:0/);
  assert.equal(invoke(false), 'removed');
  assert.equal(invoke(false), 'removed');
  assert.deepEqual(nodes, [existing]);
});

test('injected origin guard refuses changed page before any DOM access', () => {
  for (const [origin, protocol] of [['https://other.example','https:'], ['https://gemini.google.com','blob:']]) {
    const { invoke, context } = fixture(origin, protocol);
    delete context.document;
    assert.equal(invoke(true), 'wrong-origin');
    assert.equal(invoke(false), 'wrong-origin');
  }
});

test('pagehide and same-document navigation remove only own marker', () => {
  const { nodes, invoke, page, navigation } = fixture();
  for (const [target, type] of [[page, 'pagehide'], [navigation, 'navigate']]) {
    invoke(true);
    target.dispatchEvent(new Event(type));
    assert.equal(nodes.length, 0);
  }
});

function browser(url, result = 'shown') {
  const calls = [];
  return {
    calls,
    tabs: { async query(options) {
      calls.push(options);
      return [{ id: 7, url }];
    }},
    scripting: { async executeScript(options) {
      calls.push(options);
      if (result instanceof Error) throw result;
      return [{ result }];
    }},
  };
}

test('preflight exact origin and HTTPS protocol, no injection for other sites', async () => {
  for (const url of ['https://gemini.google.com.evil.example/', 'https://gemini.google.com@evil.example/', 'http://gemini.google.com/', 'https://gemini.google.com:8443/', 'blob:https://gemini.google.com/id']) {
    const api = browser(url);
    assert.equal(await markSelectedTab(api, true), 'wrong-origin');
    assert.equal(api.calls.length, 1);
  }
});

test('only selected tab, fixed function and boolean, normalized failure and race', async () => {
  const api = browser('https://gemini.google.com/synthetic?unused=1#unused');
  assert.equal(await markSelectedTab(api, true), 'shown');
  assert.deepEqual(api.calls, [{ active: true, currentWindow: true }, { target: { tabId: 7 }, func: setPageMarker, args: [true] }]);
  assert.equal(await markSelectedTab(browser('https://gemini.google.com/', 'removed'), false), 'removed');
  assert.equal(await markSelectedTab(browser('https://gemini.google.com/', 'wrong-origin'), true), 'wrong-origin');
  assert.equal(await markSelectedTab(browser('https://gemini.google.com/', Error('private URL')), true), 'unavailable');
  assert.equal(await markSelectedTab(browser(undefined), true), 'unavailable');
  assert.equal(await markSelectedTab(browser('https://gemini.google.com/', 'unexpected'), true), 'unavailable');
});

test('binding is inert until trusted click; errors are static', async () => {
  const api = browser('https://gemini.google.com/', Error('private URL'));
  const button = () => ({ addEventListener(type, fn) { assert.equal(type, 'click'); this.click = fn; } });
  const showButton = button(), removeButton = button(), status = {};
  bindPageMarker({ browser: api, showButton, removeButton, status });
  assert.equal(api.calls.length, 0);
  await showButton.click({ isTrusted: false });
  assert.equal(api.calls.length, 0);
  await showButton.click({ isTrusted: true });
  assert.equal(api.calls.length, 2);
  assert.match(status.textContent, /无法操作当前页面/);
  assert.doesNotMatch(status.textContent, /private URL/);
  assert.equal(showButton.disabled, false);
});

test('trusted remove click is fixed, and pending rejects either second click', async () => {
  const api = browser('https://gemini.google.com/', 'removed');
  let finishQuery;
  const firstQuery = new Promise(resolve => { finishQuery = resolve; });
  const query = api.tabs.query;
  api.tabs.query = async options => {
    const first = api.calls.length === 0;
    const tabs = await query(options);
    // Only the first request waits. A broken pending guard fails assertions
    // instead of leaving the test hung on a second deferred request.
    if (first) await firstQuery;
    return tabs;
  };
  const button = () => ({ addEventListener(type, fn) { assert.equal(type, 'click'); this.click = fn; } });
  const showButton = button(), removeButton = button(), status = {};
  bindPageMarker({ browser: api, showButton, removeButton, status });
  const removing = removeButton.click({ isTrusted: true });
  assert.equal(showButton.disabled, true);
  assert.equal(removeButton.disabled, true);
  await showButton.click({ isTrusted: true });
  await removeButton.click({ isTrusted: true });
  assert.deepEqual(api.calls, [{ active: true, currentWindow: true }]);
  finishQuery();
  await removing;
  assert.deepEqual(api.calls, [
    { active: true, currentWindow: true },
    { target: { tabId: 7 }, func: setPageMarker, args: [false] },
  ]);
  assert.match(status.textContent, /本页标记已移除/);
  assert.equal(showButton.disabled, false);
  assert.equal(removeButton.disabled, false);
});
