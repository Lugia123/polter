import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { runPageBridge, bindPageBridge, bridgeSelectedTab } from '../../../plugins/web-agent/chrome-extension/src/page-bridge.js';

function fixture({ input = true, send = () => {}, origin = 'https://gemini.google.com', pathname = '/app', deferredSend = false, insertSucceeds = true } = {}) {
  const nodes = [], page = new EventTarget(), navigation = new EventTarget();
  let observer, clicks = 0, focused = false, selected = null, insertions = 0;
  const mutate = () => observer?.();
  function node(tagName, selectors, textContent = '', attributes = {}, parent = null) {
    const n = Object.assign(new EventTarget(), {
      tagName, selectors, textContent, parent,
      querySelectorAll: selector => nodes.filter(child => child.parent === n && child.selectors.includes(selector)),
      getClientRects: () => [1], closest: () => null,
      getAttribute: key => attributes[key] ?? null,
      focus() { this.focused = true; },
    });
    nodes.push(n);
    return n;
  }
  const editor = input ? node('DIV', ['rich-textarea .ql-editor[role="textbox"]', '[contenteditable="true"][role="textbox"]', '[contenteditable]'], '', { role: 'textbox', class: 'ql-editor ql-blank', 'aria-label': '为 Gemini 输入提示' }) : null;
  const button = node('BUTTON', ['button[aria-label="发送"]', 'button'], '', { 'aria-label': '发送' });
  if (deferredSend) nodes.splice(nodes.indexOf(button), 1);
  const loc = new URL(origin + pathname);
  const navigate = url => {
    const destination = new URL(url, loc.href);
    const event = new Event('navigate');
    Object.defineProperty(event, 'destination', { value: { url: destination.href } });
    navigation.dispatchEvent(event);
    loc.href = destination.href;
    mutate();
  };
  button.click = () => { clicks++; send({ node, mutate, navigate, button }); };
  const body = { textContent: 'PRIVATE unrelated user text' };
  const context = vm.createContext({
    document: {
      body, querySelectorAll: selector => nodes.filter(n => selector.split(', ').some(s => n.selectors.includes(s))),
      createRange() { return { selectNodeContents(n) { this.node = n; }, collapse() {} }; },
      execCommand(command, showUI, text) {
        assert.equal(command, 'insertText');
        assert.equal(showUI, false);
        assert.equal(focused, true);
        assert.equal(editor.focused, true);
        assert.equal(selected?.node, editor);
        insertions++;
        if (!insertSucceeds) return false;
        editor.textContent = text;
        if (deferredSend) queueMicrotask(() => { nodes.push(button); mutate(); });
        return true;
      },
    },
    window: { focus() { focused = true; } },
    getSelection: () => ({ removeAllRanges() { selected = null; }, addRange(range) { selected = range; } }),
    location: loc, URL,
    navigation, addEventListener: page.addEventListener.bind(page), removeEventListener: page.removeEventListener.bind(page),
    MutationObserver: class {
      constructor(fn) { this.callback = fn; }
      observe() { observer = this.callback; }
      disconnect() { observer = undefined; }
    },
    Event, setTimeout, clearTimeout,
  });
  return { editor, node, mutate, navigate, page, context, insertions: () => insertions, clicks: () => clicks, observing: () => !!observer,
    invoke: (action = 'send', text = 'hello', timeout = 100, quiet = 10) =>
      vm.runInContext('(' + runPageBridge.toString() + ')(' + JSON.stringify(action) + ',' + JSON.stringify(text) + ',' + timeout + ',' + quiet + ')', context),
  };
}

test('bridge sends once, dispatches input/change and reads only latest answer container', async () => {
  const f = fixture({ deferredSend: true, send({ node }) {
    const wrapper = node('MODEL-RESPONSE', ['model-response'], 'Gemini 说 <b>plain answer</b>');
    node('MESSAGE-CONTENT', ['model-response message-content', 'message-content'], '<b>plain answer</b>', {}, wrapper);
    node('STRUCTURED-CONTENT-CONTAINER', ['.model-response-text', 'model-response .model-response-text'], 'alternative', {}, wrapper);
  } });
  const events = [];
  for (const type of ['input', 'change']) f.editor.addEventListener(type, () => events.push(type));
  f.node('MODEL-RESPONSE', ['model-response'], 'old answer');
  const result = await f.invoke();
  assert.equal(f.editor.textContent, 'hello');
  assert.equal(f.insertions(), 1, 'Quill must use native insertion');
  assert.deepEqual(events, ['input', 'change']);
  assert.equal(f.clicks(), 1);
  assert.equal(result.text, '<b>plain answer</b>');
  assert.equal(f.observing(), false);
});

test('bridge capture is read-only and never falls back to entire page', async () => {
  const f = fixture();
  assert.equal((await f.invoke('capture')).error, 'no-answer');
  f.node('MODEL-RESPONSE', ['model-response'], 'actual');
  assert.equal((await f.invoke('capture')).text, 'actual');
  assert.equal(f.editor.textContent, '');
  assert.equal(f.clicks(), 0);
});

test('bridge missing input returns only bounded candidate metadata', async () => {
  const f = fixture({ input: false });
  const result = await f.invoke();
  assert.equal(result.error, 'no-input');
  assert.equal(result.candidates[0].ariaLabel, '发送');
  assert.equal(result.candidates[0].tag, 'BUTTON');
  assert.equal(f.clicks(), 0);
});

test('bridge visible sign-in entry without editor returns not-logged-in', async () => {
  const f = fixture({ input: false });
  f.node('A', ['a[href^="https://accounts.google.com/signin"]']);
  assert.equal((await f.invoke()).error, 'not-logged-in');
  assert.equal(f.clicks(), 0);
});

test('bridge visible challenge stops before any input or click', async () => {
  const f = fixture();
  f.node('DIV', ['[data-sitekey]']);
  assert.equal((await f.invoke()).error, 'blocked');
  assert.equal(f.editor.textContent, '');
  assert.equal(f.clicks(), 0);
});

test('bridge timeout never returns unchanged prior answer', async () => {
  const f = fixture();
  f.node('MODEL-RESPONSE', ['model-response'], 'old');
  assert.equal((await f.invoke('send', 'hello', 25)).error, 'timeout');
  assert.equal(f.observing(), false);
});

test('bridge navigation interrupts pending response and cleans up observer', async () => {
  const f = fixture();
  const result = f.invoke();
  f.navigate('/u/2/other');
  assert.equal((await result).error, 'page-changed');
  assert.equal(f.observing(), false);
});

test('bridge keeps waiting after send changes SPA route to a conversation', async () => {
  const f = fixture({ pathname: '/u/2/app?pageId=none', deferredSend: true, send({ navigate, node, mutate }) {
    navigate('/u/2/app/761fda98788ed26e?pageId=none');
    const wrapper = node('MODEL-RESPONSE', ['model-response'], 'Gemini 说 hello');
    node('MESSAGE-CONTENT', ['message-content', 'model-response message-content'], 'hello', {}, wrapper);
    mutate();
  } });
  assert.equal((await f.invoke()).text, 'hello', 'same-app navigation must not abort');
  assert.equal(f.clicks(), 1);
});

test('bridge full document unload or external origin aborts', async () => {
  for (const interrupt of [f => f.page.dispatchEvent(new Event('pagehide')), f => f.navigate('https://example.invalid/app')]) {
    const f = fixture();
    const promise = f.invoke();
    interrupt(f);
    assert.equal((await promise).error, 'page-changed');
    assert.equal(f.observing(), false);
  }
});

test('bridge failed Quill insertion does not send', async () => {
  const f = fixture({ insertSucceeds: false });
  assert.equal((await f.invoke()).error, 'input-failed');
  assert.equal(f.clicks(), 0);
  assert.equal(f.observing(), false);
});

test('bridge resets stability on second streamed append', async () => {
  const f = fixture({ send({ node, mutate }) {
    const n = node('MODEL-RESPONSE', ['model-response'], 'first');
    setTimeout(() => { n.textContent += ' second'; mutate(); }, 5);
  } });
  assert.equal((await f.invoke('send', 'hello', 150, 30)).text, 'first second');
});

test('bridge trusted click is required, capture never sends, pending rejects duplicate clicks', async () => {
  const calls = [], button = () => ({ addEventListener(type, fn) { this.click = fn; } });
  const sendButton = button(), captureButton = button(), result = {}, status = {}, candidates = {};
  let release;
  const api = { tabs: { async query() { calls.push('query'); return [{ id: 4, url: 'https://gemini.google.com/app' }]; } },
    scripting: { async executeScript(options) { calls.push(options); await new Promise(r => { release = r; }); return [{ result: { text: '<img src=x>' } }]; } } };
  bindPageBridge({ browser: api, sendButton, captureButton, message: { value: 'hello' }, result, status, candidates });
  assert.equal(calls.length, 0);
  // The negative control must not hang if the trusted-click guard is removed.
  const fake = sendButton.click({ isTrusted: false });
  await Promise.resolve();
  release?.();
  await fake;
  assert.equal(calls.length, 0, 'untrusted click must not query or send');
  const pending = sendButton.click({ isTrusted: true });
  await Promise.resolve();
  await captureButton.click({ isTrusted: true });
  assert.equal(calls.length, 2);
  assert.deepEqual(calls[1].args, ['send', 'hello']);
  release();
  await pending;
  assert.equal(result.textContent, '<img src=x>');
  const capture = captureButton.click({ isTrusted: true });
  await Promise.resolve();
  assert.deepEqual(calls[3].args, ['capture', '']);
  release();
  await capture;
});

test('bridge accepts plain and account-indexed app routes, rejects unrelated pages', async () => {
  for (const pathname of ['/app', '/app/conversation', '/u/2/app', '/u/2/app/conversation']) {
    const f = fixture({ pathname });
    f.node('MODEL-RESPONSE', ['model-response'], 'answer');
    assert.equal((await f.invoke('capture')).text, 'answer');
    const api = {
      tabs: { async query() { return [{ id: 4, url: 'https://gemini.google.com' + pathname + '?pageId=none' }]; } },
      scripting: { async executeScript({ target }) {
        assert.deepEqual(target, { tabId: 4 });
        return [{ result: { text: 'answer' } }];
      } },
    };
    assert.equal((await bridgeSelectedTab(api, 'capture', '')).text, 'answer');
  }
  const f = fixture({ pathname: '/u/2/other' });
  assert.equal((await f.invoke('capture')).error, 'wrong-page');
});
