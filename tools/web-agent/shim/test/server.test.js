import { test } from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { spawn, execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, symlinkSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { runInNewContext } from 'node:vm';
import { expandReview } from '../git-review.js';
import { createShim, listen, MAX_PROMPT_CHARS } from '../server.js';
import { createGeminiDriver, isGeminiApp } from '../driver-applescript.js';

const fakeTab = (id, conversationUrl = 'https://gemini.google.com/u/2/app/fake-' + id) =>
  ({windowId:'1', tabId:String(id), conversationUrl});
const driveGemini = (prompt, {run, wait} = {}) => createGeminiDriver({run, wait})(prompt);

async function fixture(t, driver, {autoConversation = true, closeTab = driver.closeTab ?? (async () => true)} = {}) {
  let nextId = 0;
  const server = listen(createShim(async (prompt, route) => {
    const result = await driver(prompt, route);
    if (autoConversation && typeof result?.text === 'string' && !('tab' in result)) {
      return {...result, tab: route.tab ?? fakeTab(++nextId)};
    }
    return result;
  }, {closeTab}), 0);
  await once(server, 'listening');
  t.after(() => new Promise(resolve => server.close(resolve)));
  assert.equal(server.address().address, '127.0.0.1');
  const base = `http://127.0.0.1:${server.address().port}/v1`;
  return {
    models: () => fetch(base + '/models'),
    respond: (body, headers = {}) => fetch(base + '/responses', {
      method:'POST', headers: {'Content-Type':'application/json', ...headers},
      body: JSON.stringify(body),
    }),
    complete: (messages = [{role:'user', content:'hello'}], headers = {}, stream = false) =>
      fetch(base + '/chat/completions', {
        method:'POST', headers: {'Content-Type':'application/json', ...headers},
        body: JSON.stringify({messages, stream}),
      }),
  };
}
async function expectError(response, status, code) {
  assert.equal(response.status, status);
  const body = await response.json();
  assert.equal(body.error.code, code);
  assert.equal(typeof body.error.message, 'string');
  assert.equal(typeof body.error.type, 'string');
  assert.equal(body.error.param, null);
}

test('models and completion include history before the last user message', async t => {
  const api = await fixture(t, async prompt => {
    assert.equal(prompt, '[历史]\n[用户] first\n[当前问题]\n最后一句');
    return {text:'回答'};
  });
  const models = await api.models();
  assert.equal(models.status, 200);
  assert.deepEqual(await models.json(), {data:[{id:'gemini-web', object:'model'}]});
  const response = await api.complete([
    {role:'user',content:'first'}, {role:'user',content:'最后一句'},
    {role:'assistant',content:'ignore'},
  ]);
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.match(body.id, /^chatcmpl-/);
  assert.equal(body.object, 'chat.completion');
  assert.ok(Number.isInteger(body.created));
  assert.equal(body.model, 'gemini-web');
  assert.deepEqual(body.choices, [{index:0,message:{role:'assistant',content:'回答'},finish_reason:'stop'}]);
});

for (const [code, status] of [
  ['no-tab',503], ['wrong-browser-instance',503], ['tab-lost',502], ['not-logged-in',401], ['timeout',504],
  ['page-changed',502], ['no-input',502], ['blocked',429],
]) {
  test(`preserves ${code}`, async t => {
    const api = await fixture(t, async () => ({error:code}));
    await expectError(await api.complete(), status, code);
  });
}
test('driver exception is sanitized and releases the lock', async t => {
  let calls = 0;
  const api = await fixture(t, async () => {
    if (++calls === 1) throw new Error('private driver detail');
    return {text:'retry'};
  });
  await expectError(await api.complete(), 502, 'driver-error');
  assert.equal((await api.complete()).status, 200);
});
test('second concurrent request gets 429 without calling driver', async t => {
  let release, entered;
  const started = new Promise(resolve => {entered = resolve;});
  const hold = new Promise(resolve => {release = resolve;});
  let calls = 0;
  const api = await fixture(t, async () => {
    ++calls;
    entered();
    await hold;
    return {text:'done'};
  });
  const first = api.complete();
  await started;
  try {
    await expectError(await api.complete(), 429, 'busy');
    assert.equal(calls, 1);
  } finally {
    release();
    await first;
  }
  assert.equal((await api.complete()).status, 200);
  assert.equal(calls, 2);
});
test('browser requests and invalid prompts cannot reach driver', async t => {
  const api = await fixture(t, async () => assert.fail('driver called'));
  await expectError(await api.complete(undefined, {Origin:'https://example.com'}), 403, 'browser-request');
  await expectError(await api.complete([{role:'assistant',content:'hi'}]), 400, 'empty-message');
});
test('Gemini tab URL requires exact HTTPS origin and app path', () => {
  for (const url of ['https://gemini.google.com/app', 'https://gemini.google.com/u/1/app/abc'])
    assert.equal(isGeminiApp(url), true);
  for (const url of ['http://gemini.google.com/app', 'https://gemini.google.com.evil.test/app',
    'https://gemini.google.com/about', 'https://gemini.google.com/application',
    'https://gemini.google.com/u/x/app', 'https://example.com/?gemini.google.com/app'])
    assert.equal(isGeminiApp(url), false);
});

test('enumeration selects a Gemini account and sends only in the newly created tab ID', async () => {
  const chrome = fakeChrome();
  const result = await chrome.driver('hello');
  assert.deepEqual(result, {text:'reply', tab:fakeTab(101, 'https://gemini.google.com/u/2/app/chat-101')});
  assert.deepEqual(chrome.created, ['101']);
  assert.deepEqual(chrome.sent, ['101']);
  assert.ok(chrome.calls.filter(args => args[1]?.includes('execute javascript js')).every(args =>
    args[2] === '1' && args[3] === '101'));
  assert.equal(chrome.tabs.has('2'), true);
  assert.equal(chrome.tabs.has('3'), true);
});

test('literal tab separators and malformed IDs never reach execution', async () => {
  const calls = [];
  const result = await driveGemini('hello', {run: async file => {
    calls.push(file);
    if (file === '/usr/bin/pgrep') return {stdout:''};
    return {stdout: [
      '311003116tab311004051tabhttps://gemini.google.com/u/2/app/761fda98788ed26e?pageId=none',
      'not-a-window-id\t311004051\thttps://gemini.google.com/app',
    ].join('\n')};
  }});
  assert.deepEqual(result, {error:'no-tab'});
  assert.deepEqual(calls, ['/usr/bin/osascript', '/usr/bin/pgrep']);
});

test('enumeration script never concatenates bare Chrome tab terminology', async () => {
  let script;
  await driveGemini('hello', {run: async (file, args) => {
    if (file === '/usr/bin/osascript') script = args[1];
    return {stdout:''};
  }});
  assert.doesNotMatch(script, /&\s*tab\s*&/i);
  assert.match(script, /set fieldSeparator to ASCII character 9/);
  assert.match(script, /& fieldSeparator & \(id of t\) & fieldSeparator &/);
});

test('streaming completion emits role, whole content, stop, and DONE', async t => {
  const prompts = [];
  const api = await fixture(t, async prompt => {
    prompts.push(prompt);
    return {text:'整段\n回答'};
  });
  const response = await api.complete([
    {role:'system', content:'ignore'},
    {role:'user', content:'first'},
    {role:'assistant', content:'previous'},
    {role:'user', content:'last'},
  ], {}, true);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('content-type'), 'text/event-stream');
  assert.equal(response.headers.get('cache-control'), 'no-cache');
  assert.equal(response.headers.get('connection'), 'keep-alive');
  const frames = (await response.text()).split('\n\n');
  assert.equal(frames.length, 5);
  assert.equal(frames[3], 'data: [DONE]');
  assert.equal(frames[4], '');
  const chunks = frames.slice(0, 3).map(frame => {
    assert.ok(frame.startsWith('data: '));
    return JSON.parse(frame.slice(6));
  });
  const {id, created} = chunks[0];
  assert.match(id, /^chatcmpl-/);
  assert.ok(Number.isInteger(created));
  const base = {id, created, model:'gemini-web', object:'chat.completion.chunk'};
  assert.deepEqual(chunks, [
    {...base, choices:[{index:0,delta:{role:'assistant'},finish_reason:null}]},
    {...base, choices:[{index:0,delta:{content:'整段\n回答'},finish_reason:null}]},
    {...base, choices:[{index:0,delta:{},finish_reason:'stop'}]},
  ]);
  const nonStream = await api.complete([{role:'user',content:'last'}]);
  assert.equal(nonStream.status, 200);
  assert.equal((await nonStream.json()).choices[0].message.content, '整段\n回答');
  assert.deepEqual(prompts, [
    '[系统]\nignore\n[历史]\n[用户] first\n[助手] previous\n[当前问题]\nlast',
    '[当前问题]\nlast',
  ]);
});

test('streaming driver errors remain ordinary JSON before frames', async t => {
  let calls = 0;
  const api = await fixture(t, async () => {
    if (++calls === 1) return {error:'no-input'};
    throw new Error('private detail');
  });
  for (const code of ['no-input', 'driver-error']) {
    const response = await api.complete(undefined, {}, true);
    assert.match(response.headers.get('content-type'), /^application\/json/);
    await expectError(response, 502, code);
  }
});

test('streaming requests share the concurrency lock', async t => {
  let release, entered;
  const started = new Promise(resolve => {entered = resolve;});
  const hold = new Promise(resolve => {release = resolve;});
  let calls = 0;
  const api = await fixture(t, async () => {
    ++calls;
    entered();
    await hold;
    return {text:'done'};
  });
  const first = api.complete(undefined, {}, true);
  await started;
  try {
    const second = await api.complete(undefined, {}, true);
    assert.match(second.headers.get('content-type'), /^application\/json/);
    await expectError(second, 429, 'busy');
    assert.equal(calls, 1);
  } finally {
    release();
    await (await first).text();
  }
  const next = await api.complete(undefined, {}, true);
  assert.equal(next.status, 200);
  assert.match(await next.text(), /data: \[DONE\]\n\n$/);
  assert.equal(calls, 2);
});

test('large client context is accepted and oversized history is dropped', async t => {
  const received = [];
  const api = await fixture(t, async prompt => {
    received.push(prompt);
    return {text:'accepted'};
  });
  const messages = [
    {role:'system', content:'keep system'},
    {role:'user', content:'u'.repeat(100 * 1024)},
    {role:'assistant', content:'a'.repeat(100 * 1024)},
    {role:'user', content:'短句'},
  ];
  const response = await api.complete(messages, {}, true);
  assert.equal(response.status, 200);
  assert.match(await response.text(), /data: \[DONE\]\n\n$/);
  assert.deepEqual(received, ['[系统]\nkeep system\n[当前问题]\n短句']);
});

test('requests above 4 MiB get an explicit 413 without calling the driver', async t => {
  let calls = 0;
  const api = await fixture(t, async () => {
    ++calls;
    return {text:'unexpected'};
  });
  const response = await api.complete([
    {role:'system', content:'x'.repeat(4 * 1024 * 1024)},
    {role:'user', content:'short'},
  ]);
  await expectError(response, 413, 'request-too-large');
  assert.equal(calls, 0);
});

test('prompt template omits empty sections and combines multiple system messages', async t => {
  const prompts = [];
  const api = await fixture(t, async prompt => {
    prompts.push(prompt);
    return {text:'ok'};
  });
  for (const messages of [
    [{role:'user',content:'alone'}],
    [{role:'system',content:'rule one'}, {role:'system',content:'rule two'}, {role:'user',content:'ask'}],
    [{role:'system',content:'  '}, {role:'user',content:'blank history ignored'}],
  ]) {
    assert.equal((await api.complete(messages)).status, 200);
  }
  assert.deepEqual(prompts, [
    '[当前问题]\nalone',
    '[系统]\nrule one\nrule two\n[当前问题]\nask',
    '[当前问题]\nblank history ignored',
  ]);
});

test('prompt template preserves two prior turns in chronological order', async t => {
  const api = await fixture(t, async prompt => {
    assert.equal(prompt, '[系统]\nrule\n[历史]\n[用户] u1\n[助手] a1\n[用户] u2\n[助手] a2\n[当前问题]\nu3');
    return {text:'ok'};
  });
  assert.equal((await api.complete([
    {role:'system',content:'rule'},
    {role:'user',content:'u1'}, {role:'assistant',content:'a1'},
    {role:'user',content:'u2'}, {role:'assistant',content:'a2'},
    {role:'user',content:'u3'},
  ])).status, 200);
});

test('prompt limit removes oldest history, retaining system and current question', async t => {
  const logs = [];
  t.mock.method(console, 'warn', line => logs.push(line));
  const kept = 'z'.repeat(MAX_PROMPT_CHARS - 100);
  const api = await fixture(t, async prompt => {
    assert.ok(prompt.length <= MAX_PROMPT_CHARS);
    assert.equal(prompt, '[系统]\nrule\n[历史]\n[用户] newer\n[助手] ' + kept + '\n[当前问题]\nquestion');
    return {text:'ok'};
  });
  const response = await api.complete([
    {role:'system',content:'rule'},
    {role:'user',content:'oldest'},
    {role:'assistant',content:'old assistant ' + 'x'.repeat(200)},
    {role:'user',content:'newer'}, {role:'assistant',content:kept},
    {role:'user',content:'question'},
  ]);
  assert.equal(response.status, 200);
  assert.equal(logs.length, 1);
  assert.match(logs[0], /dropped 2 oldest history entries/);
  assert.doesNotMatch(logs[0], /old assistant|question/);
});

test('large system section is dropped whole while history and question remain', async t => {
  const logs = [];
  t.mock.method(console, 'warn', line => logs.push(line));
  const prompts = [];
  const api = await fixture(t, async prompt => {
    prompts.push(prompt);
    return {text:'ok'};
  });
  const atLimit = 's'.repeat(2000 - '[系统]\n\n'.length);
  const history = [
    {role:'user',content:'earlier'}, {role:'assistant',content:'answer'},
    {role:'user',content:'question'},
  ];
  assert.equal((await api.complete([{role:'system',content:atLimit}, ...history])).status, 200);
  assert.equal((await api.complete([{role:'system',content:atLimit + 'x'}, ...history])).status, 200);
  assert.equal((await api.complete([{role:'system',content:'s'.repeat(MAX_PROMPT_CHARS)}, ...history])).status, 200);
  const suffix = '[历史]\n[用户] earlier\n[助手] answer\n[当前问题]\nquestion';
  assert.deepEqual(prompts, ['[系统]\n' + atLimit + '\n' + suffix, suffix, suffix]);
  assert.equal(logs.length, 2);
  assert.match(logs[0], /dropped system section \(2001 UTF-16 units\)/);
  assert.match(logs[1], /dropped system section \(8198 UTF-16 units\)/);
});

test('question near the budget wins over system and label without truncation', async t => {
  const prompts = [];
  const api = await fixture(t, async prompt => {
    prompts.push(prompt);
    return {text:'ok'};
  });
  const current = 'q'.repeat(MAX_PROMPT_CHARS);
  assert.equal((await api.complete([{role:'system',content:'short rule'}, {role:'user',content:current}])).status, 200);
  assert.deepEqual(prompts, [current]);
});

test('missing or blank current user and oversized user content are rejected', async t => {
  const api = await fixture(t, async () => assert.fail('driver called'));
  for (const messages of [[], [{role:'user',content:'   '}], [{role:'system',content:'rule'}]]) {
    await expectError(await api.complete(messages), 400, 'empty-message');
  }
  await expectError(await api.complete([
    {role:'user',content:'u'.repeat(MAX_PROMPT_CHARS + 1)},
  ]), 400, 'prompt-too-large');
});

test('different first user keys create separate conversations and same key reuses', async t => {
  const requests = [];
  const api = await fixture(t, async (_prompt, route) => {
    requests.push(route.tab);
    return {text:'ok', tab:route.tab ?? fakeTab(requests.length)};
  }, {autoConversation:false});
  const send = async messages => assert.equal((await api.complete(messages)).status, 200);
  await send([{role:'user',content:'A original'}]);
  await send([{role:'user',content:'B original'}]);
  await send([
    {role:'system',content:'system may change'},
    {role:'user',content:'A original'}, {role:'assistant',content:'a reply'},
    {role:'user',content:'follow-up A'},
  ]);
  assert.deepEqual(requests, [null, null, fakeTab(1)]);
});

test('conversation pool keeps eight most recently used keys and closes only created tabs', async t => {
  const chrome = fakeChrome();
  const api = await fixture(t, chrome.driver, {autoConversation:false});
  const send = async key => assert.equal((await api.complete([{role:'user',content:key}])).status, 200);
  for (let i=0; i<8; i++) await send('key-' + i);
  await send('key-0'); // refresh oldest
  await send('key-8'); // evicts key-1
  await send('key-0');
  await send('key-1'); // creates a new tab and evicts key-2
  assert.deepEqual(chrome.created, ['101','102','103','104','105','106','107','108','109','110']);
  assert.deepEqual(chrome.closed, ['102','103']);
  assert.deepEqual(chrome.sent.slice(-4), ['101','109','101','110']);
  assert.equal(chrome.tabs.has('2'), true);
  assert.equal(chrome.tabs.has('3'), true);
  // A caller cannot use even a valid-looking original tab as an owned close.
  const before = chrome.calls.length;
  assert.equal(await chrome.driver.closeTab(fakeTab(2, chrome.tabs.get('2').url)), false);
  assert.equal(chrome.calls.length, before);
});

test('new conversation failure never falls back or records an invalid route', async t => {
  const routes = [];
  const api = await fixture(t, async (_prompt, route) => {
    routes.push(route.tab);
    if (routes.length === 1) return {error:'new-conversation-failed'};
    if (routes.length === 2) return {text:'wrong', tab:fakeTab(2, 'https://gemini.google.com/u/2/app')};
    return {text:'ok', tab:fakeTab(3, 'https://gemini.google.com/u/2/app/good')};
  }, {autoConversation:false});
  for (let i=0; i<2; i++) await expectError(await api.complete(), 502, 'new-conversation-failed');
  assert.equal((await api.complete()).status, 200);
  assert.deepEqual(routes, [null, null, null]);
});

test('new key cannot claim another active key conversation URL', async t => {
  const api = await fixture(t, async () => ({text:'reply', tab:fakeTab(1, 'https://gemini.google.com/app/shared')}), {autoConversation:false});
  assert.equal((await api.complete([{role:'user',content:'A'}])).status, 200);
  await expectError(await api.complete([{role:'user',content:'B'}]), 502, 'new-conversation-failed');
});

test('driver reuses the same owned tab without creating or navigating another', async () => {
  const chrome = fakeChrome();
  const first = await chrome.driver('hello');
  const second = await chrome.driver('again', {tab:first.tab});
  assert.deepEqual(second, first);
  assert.deepEqual(chrome.created, ['101']);
  assert.deepEqual(chrome.sent, ['101','101']);
  assert.equal(chrome.tabs.has('2'), true);
});

test('driver reports creation and login failures before sending', async () => {
  for (const failure of ['create', 'login', 'existing-id']) {
    const chrome = fakeChrome({failure});
    const result = await chrome.driver('secret prompt');
    if (failure === 'existing-id') {
      const originalTabCalls = chrome.calls.filter(args => args[3] === '2');
      assert.equal(originalTabCalls.length, 0, 'an existing tab ID must be rejected before any script runs there');
    }
    assert.deepEqual(result, {error:'new-conversation-failed'});
    assert.deepEqual(chrome.sent, []);
    assert.ok(chrome.calls.every(args => !args.some(arg => arg.includes('secret prompt'))));
  }
});

for (const [count, code] of [[2, 'wrong-browser-instance'], [1, 'no-tab']]) {
  test(`empty tab enumeration with ${count} Chrome browser process(es) returns ${code}`, async () => {
    const calls = [];
    const result = await driveGemini('hello', {run: async (file, args) => {
      calls.push(file);
      if (file === '/usr/bin/osascript') return {stdout:''};
      assert.equal(file, '/usr/bin/pgrep');
      assert.equal(args[0], '-af');
      assert.match(args[1], /Google Chrome\[\.\]app\/Contents\/MacOS\/Google Chrome/);
      return {stdout: Array.from({length:count}, (_,i) =>
        `${100+i} /Applications/Google Chrome.app/Contents/MacOS/Google Chrome`).join('\n')};
    }});
    assert.deepEqual(result, {error:code});
    assert.deepEqual(calls, ['/usr/bin/osascript', '/usr/bin/pgrep']);
  });
}

// A fake Chrome transport with independent tab documents and explicit ownership
// markers. No subprocess is spawned; even the close proof runs in an isolated VM.
function fakeChrome({failure} = {}) {
  const root = 'https://gemini.google.com/u/2/app';
  const tabs = new Map([
    ['2', {url:root + '/user-existing', owner:null, answers:6, users:4}],
    ['3', {url:'https://example.com/', owner:null, answers:0, users:0}],
  ]);
  const calls = [], created = [], sent = [], closed = [];
  let next = 100;
  const run = async (file,args) => {
    assert.equal(file, '/usr/bin/osascript');
    calls.push(args);
    const script = args[1];
    if (script.includes('repeat with w in windows')) {
      return {stdout:[...tabs].map(([id,page]) => ['1',id,page.url].join('\t')).join('\n')};
    }
    if (script.includes('make new tab')) {
      assert.equal(args[2], '1');
      assert.equal(args[3], root);
      if (failure === 'create') throw Object.assign(new Error('timeout'), {code:'ETIMEDOUT'});
      if (failure === 'existing-id') return {stdout:'2'};
      const id = String(++next);
      tabs.set(id, {url:root, owner:null, answers:failure === 'nonempty' ? 2 : 0, users:0});
      created.push(id);
      return {stdout:id};
    }
    const id = args[3];
    const page = tabs.get(id);
    if (!page) throw Object.assign(new Error('missing tab'), {stderr:'-1728'});
    const js = args[4];
    if (script.includes('close t')) {
      assert.ok(script.indexOf('verified is not "owned"') < script.indexOf('close t'));
      const result = runInNewContext(js, {location:new URL(page.url), window:{__polterShimOwner:page.owner}});
      if (result === 'owned') {
        closed.push(id);
        tabs.delete(id);
        return {stdout:'closed'};
      }
      return {stdout:'lost'};
    }
    assert.notEqual(id, '2', 'never execute a script in user Gemini tab');
    assert.notEqual(id, '3', 'never execute a script in user non-Gemini tab');
    if (js.includes('answers:')) {
      return {stdout:JSON.stringify({
        ...page, ready:failure !== 'login', login:failure === 'login',
      })};
    }
    if (js.includes('runPageBridge')) {
      if (failure === 'pre-send-nonempty') {
        const document = {querySelectorAll: selector => selector.includes('model-response') ? [1] : []};
        // Execute actual guard; any attempt to start the bridge would throw.
        return {stdout:runInNewContext(js, {document,location:new URL(page.url)})};
      }
      const marker = JSON.parse(js.match(/window\.__polterShimOwner = ("[^"]+");/)[1]);
      if (page.owner) assert.equal(marker, page.owner);
      else page.owner = marker;
      sent.push(id);
      page.url = root + '/chat-' + id;
      page.answers++;
      return {stdout:'started'};
    }
    if (js.includes('state: window[')) return {stdout:JSON.stringify({
      state:{state:'done',result:{text:'reply'}},url:page.url,owner:page.owner,
    })};
    if (js.startsWith('delete ')) return {stdout:'true'};
    throw new Error('unexpected script');
  };
  return {tabs,calls,created,sent,closed,driver:createGeminiDriver({run,wait:async () => {}})};
}

test('new dedicated tab with existing answer nodes is rejected before sending', async () => {
  const chrome = fakeChrome({failure:'nonempty'});
  assert.deepEqual(await chrome.driver('private prompt'), {error:'new-conversation-failed'});
  assert.deepEqual(chrome.created, ['101']);
  assert.deepEqual(chrome.sent, []);
  assert.ok(chrome.calls.every(args => !args.some(arg => arg.includes('private prompt'))));
});

test('new chat bootstrap independently refuses existing responses immediately before sending', async () => {
  const chrome = fakeChrome({failure:'pre-send-nonempty'});
  assert.deepEqual(await chrome.driver('private prompt'), {error:'new-conversation-failed'});
  assert.deepEqual(chrome.sent, []);
});

test('lost dedicated tab returns tab-lost without creating or sending in another tab', async t => {
  const chrome = fakeChrome();
  const api = await fixture(t, chrome.driver, {autoConversation:false});
  assert.equal((await api.complete()).status, 200);
  chrome.tabs.delete('101');
  await expectError(await api.complete(), 502, 'tab-lost');
  await expectError(await api.complete(), 502, 'tab-lost');
  assert.deepEqual(chrome.created, ['101']);
  assert.deepEqual(chrome.sent, ['101']);
});

test('reloaded or navigated owned tab is no longer eligible for reuse or closing', async () => {
  for (const reason of ['marker', 'url']) {
    const chrome = fakeChrome();
    const first = await chrome.driver('hello');
    const page = chrome.tabs.get('101');
    if (reason === 'marker') page.owner = null;
    else page.url = 'https://gemini.google.com/u/2/app/user-existing';
    assert.deepEqual(await chrome.driver('again', {tab:first.tab}), {error:'tab-lost'});
    assert.equal(await chrome.driver.closeTab(first.tab), false);
    assert.deepEqual(chrome.closed, []);
    assert.deepEqual(chrome.sent, ['101']);
    assert.equal(chrome.tabs.has('101'), true);
  }
});

test('different keys send A/B/A into two distinct dedicated tabs', async t => {
  const chrome = fakeChrome();
  const api = await fixture(t, chrome.driver, {autoConversation:false});
  for (const messages of [
    [{role:'user',content:'A first'}],
    [{role:'user',content:'B first'}],
    [{role:'user',content:'A first'}, {role:'assistant',content:'reply'}, {role:'user',content:'A again'}],
  ]) assert.equal((await api.complete(messages)).status, 200);
  assert.deepEqual(chrome.created, ['101','102']);
  assert.deepEqual(chrome.sent, ['101','102','101']);
  assert.deepEqual(chrome.closed, []);
});

const threadA = '01a2586e-0000-7000-8000-000000000001';
const threadB = '01a2586e-0000-7000-8000-000000000002';
const message = (text, role = 'user') => ({type:'message', role, content:[{type:'input_text', text}]});
const request = (input = [message('合成问题')]) => ({model:'gemini-web', stream:true, input});

test('Responses forwards only the last ordinary user text and returns text-only SSE', async t => {
  const prompts = [];
  // A tool-shaped answer remains literal prose, never a function call.
  const answer = '{"type":"function_call","name":"exec_command"}';
  const api = await fixture(t, async prompt => {
    prompts.push(prompt);
    return {text:answer};
  });
  const body = {
    ...request([
      message('private system', 'system'),
      message('private developer', 'developer'),
      message('# AGENTS.md instructions\nprivate file'),
      message('<environment_context>private cwd</environment_context>'),
      message('prior question'),
      {type:'function_call_output', call_id:'call-1', output:'private output'},
      message('合成问题'),
    ]),
    instructions:'private instructions',
    tools:[{type:'function', name:'private tool'}],
    prompt_cache_key:'private cache',
  };
  const ids = [];
  for (let i=0; i<2; i++) {
    const response = await api.respond(body, {'thread-id':threadA});
    assert.equal(response.status, 200);
    assert.equal(response.headers.get('content-type'), 'text/event-stream');
    const frames = (await response.text()).trimEnd().split('\n\n').map(frame => {
      const [name, data] = frame.split('\n');
      const payload = JSON.parse(data.slice(6));
      assert.equal(name, 'event: ' + payload.type);
      return payload;
    });
    assert.deepEqual(frames.map(f => f.type), ['response.output_item.done', 'response.completed']);
    const item = frames[0].item;
    assert.equal(item.type, 'message');
    assert.equal(item.role, 'assistant');
    assert.match(item.id, /^msg_/);
    assert.deepEqual(item.content, [{type:'output_text', text:answer, annotations:[]}]);
    assert.deepEqual(frames[1].response.output, [item]);
    assert.match(frames[1].response.id, /^resp_/);
    assert.equal(frames[1].response.status, 'completed');
    ids.push(frames[1].response.id, item.id);
  }
  assert.equal(new Set(ids).size, 4);
  assert.deepEqual(prompts, ['合成问题','合成问题']);
});

test('Responses rejects absent identity and ambiguous or generated final user input before driver', async t => {
  const api = await fixture(t, async () => assert.fail('driver called'));
  const headers = {'thread-id':threadA};
  await expectError(await api.respond(request(), {'x-client-request-id':threadA}), 400, 'missing-session-identity');
  await expectError(await api.respond(request(), {'thread-id':'not-a-uuid'}), 400, 'missing-session-identity');
  await expectError(await api.respond({...request(), stream:false}, headers), 400, 'stream-required');
  await expectError(await api.respond(request(), {...headers, Origin:'https://example.com'}), 403, 'browser-request');
  for (const input of [
    [message('older'), message('<environment_context>private</environment_context>')],
    [message('# AGENTS.md instructions\nprivate\nquestion')],
    [message('question <environment_context>private</environment_context>')],
    [message('older'), {type:'function_call_output', output:'secret'}],
    [message('older'), message('developer', 'developer')],
    [{...message('question'), content:[{type:'input_text',text:'question'}, {type:'input_text',text:'context'}]}],
    [{...message('question'), content:[{type:'input_image',image_url:'private'}]}],
  ]) await expectError(await api.respond(request(input), headers), 400, 'unsupported-input');
  await expectError(await api.respond(request([message(' ')]), headers), 400, 'empty-message');
  await expectError(await api.respond(request([message('a'.repeat(MAX_PROMPT_CHARS + 1))]), headers), 400, 'prompt-too-large');
});

test('Responses routes identical questions by thread/session, independently of chat completions', async t => {
  const chrome = fakeChrome();
  const api = await fixture(t, chrome.driver, {autoConversation:false});
  for (const [input, headers] of [
    [request(), {'thread-id':threadA, 'session-id':threadA}],
    [request(), {'thread-id':threadB, 'session-id':threadA}],
    [request([message('follow up')]), {'session-id':threadA}],
  ]) {
    const response = await api.respond(input, headers);
    assert.equal(response.status, 200);
    await response.text();
  }
  assert.equal((await api.complete([{role:'user',content:'合成问题'}])).status, 200);
  assert.deepEqual(chrome.created, ['101','102','103']);
  assert.deepEqual(chrome.sent, ['101','102','101','103']);
  chrome.tabs.delete('101');
  await expectError(await api.respond(request(), {'thread-id':threadA}), 502, 'tab-lost');
  assert.deepEqual(chrome.sent, ['101','102','101','103']);
});

test('Responses and chat completions share one lock and preserve driver errors', async t => {
  let entered, release;
  const started = new Promise(resolve => {entered = resolve;});
  const hold = new Promise(resolve => {release = resolve;});
  let calls = 0;
  const api = await fixture(t, async () => {
    ++calls;
    entered();
    await hold;
    return {error:'tab-lost'};
  });
  const first = api.respond(request(), {'thread-id':threadA});
  await started;
  try {
    await expectError(await api.complete(), 429, 'busy');
    assert.equal(calls, 1);
  } finally {
    release();
    await expectError(await first, 502, 'tab-lost');
  }
  await expectError(await api.respond(request(), {'thread-id':threadB}), 502, 'tab-lost');
  assert.equal(calls, 2);
});

test('WEB-REVIEW reads exact public commit lines rather than worker file', async t => {
  const cwd = mkdtempSync(join(tmpdir(), 'shim-review-'));
  t.after(() => rmSync(cwd, {recursive:true, force:true}));
  const git = (...args) => execFileSync('git', ['-c','user.name=Fixture','-c','user.email=fixture@example.invalid','-c','commit.gpgsign=false', ...args], {cwd, stdio:['ignore','pipe','pipe']}).toString().trim();
  git('init');
  mkdirSync(join(cwd,'nested'));
  writeFileSync(join(cwd,'nested/source.txt'), 'first\n第二行\nthird\nfourth\n');
  writeFileSync(join(cwd,'binary.txt'), Buffer.from([0xff,0xfe]));
  writeFileSync(join(cwd,'large.txt'), 'x'.repeat(256 * 1024 + 1));
  symlinkSync('nested/source.txt', join(cwd,'link.txt'));
  git('add','.'); git('commit','-m','public fixture');
  const publicCommit = git('rev-parse','HEAD');
  git('update-ref','refs/remotes/origin/main',publicCommit);
  writeFileSync(join(cwd,'nested/source.txt'), 'private next commit\n');
  git('commit','-am','not public fixture');
  const privateCommit = git('rev-parse','HEAD');
  writeFileSync(join(cwd,'nested/source.txt'), 'worktree only\n');
  writeFileSync(join(cwd,'missing.txt'), 'worktree only\n');
  const reviewPrompt = reads => `WEB-REVIEW ${publicCommit}\n${reads}\n\nReview these excerpts.`;
  const previousRepo = process.env.POLTER_WEB_REVIEW_REPO;
  process.env.POLTER_WEB_REVIEW_REPO = cwd;
  t.after(() => {
    if (previousRepo === undefined) delete process.env.POLTER_WEB_REVIEW_REPO;
    else process.env.POLTER_WEB_REVIEW_REPO = previousRepo;
  });
  const read = reviewPrompt('READ 2-3 nested/source.txt');
  const direct = expandReview(read, {cwd:join(cwd,'nested'), audit:()=>{}});
  // Keep this assertion outside the HTTP driver's error sanitization: the
  // off-by-one floor prints the actual and expected numbered source lines.
  assert.equal(direct.prompt?.split('nested/source.txt (2-3): ok\n')[1], '2: 第二行\n3: third');
  const worktreeRoot = mkdtempSync(join(tmpdir(), 'shim-review-wt-'));
  t.after(() => rmSync(worktreeRoot, {recursive:true, force:true}));
  const linked = join(worktreeRoot,'linked');
  git('worktree','add','--detach',linked,publicCommit);
  assert.equal(expandReview(read, {cwd:linked, audit:()=>{}}).prompt, direct.prompt);
  const unrelated = join(worktreeRoot,'unrelated');
  // A separately cloned repo has the exact same commit and a shareable
  // baseline; without the common-dir guard it really would disclose the blob.
  git('clone','--no-local',cwd,unrelated);
  execFileSync('git',['update-ref','refs/remotes/origin/main',publicCommit], {cwd:unrelated, stdio:'ignore'});
  assert.deepEqual(expandReview(read, {cwd:unrelated,audit:()=>assert.fail('unexpected file read')}), {error:'review-repo-mismatch'});
  delete process.env.POLTER_WEB_REVIEW_REPO;
  assert.equal(expandReview(read,{cwd:unrelated,audit:()=>{}}).prompt,direct.prompt);
  process.env.POLTER_WEB_REVIEW_REPO = cwd;
  const records = [];
  const server = listen(createShim(async prompt => {
    assert.match(prompt, /2: 第二行\n3: third/);
    assert.doesNotMatch(prompt, /first|fourth|private next commit|worktree only/);
    assert.match(prompt, /missing\.txt \(1-1\): missing/);
    assert.match(prompt, /link\.txt \(1-1\): not-regular-blob/);
    assert.match(prompt, /binary\.txt \(1-1\): not-utf8-text/);
    assert.match(prompt, /large\.txt \(1-1\): blob-too-large/);
    return {text:'done', tab:fakeTab(1)};
  }, {reviewOptions:{cwd:join(cwd,'nested'),audit: record => records.push(record)}}), 0);
  await once(server, 'listening');
  t.after(() => new Promise(resolve => server.close(resolve)));
  const base = `http://127.0.0.1:${server.address().port}/v1`;
  const post = prompt => fetch(base + '/responses', {method:'POST', headers:{'Content-Type':'application/json', 'thread-id':'11111111-1111-4111-8111-111111111111'}, body:JSON.stringify({stream:true, input:[{type:'message',role:'user',content:[{type:'input_text',text:prompt}]}]})});
  const response = await post(reviewPrompt('READ 2-3 nested/source.txt\nREAD 1-1 missing.txt\nREAD 1-1 link.txt\nREAD 1-1 binary.txt\nREAD 1-1 large.txt'));
  assert.equal(response.status, 200);
  await response.text();
  assert.deepEqual(records.map(r => r.status), ['ok','missing','not-regular-blob','not-utf8-text','blob-too-large']);
  assert.ok(records.every(r => r.commit === publicCommit && Object.keys(r).sort().join(',') === 'bytes,commit,end,path,start,status'));
  for (const path of ['../README.md','/etc/passwd','tools/../README.md',':(glob)*']) await expectError(await post(reviewPrompt(`READ 1-1 ${path}`)),400,'invalid-read');
  await expectError(await post(reviewPrompt('READ 1-161 README.md')),400,'invalid-read');
  await expectError(await post(reviewPrompt('READ 1-1 README.md').replace(publicCommit,privateCommit)),400,'not-public-commit');
});


test('WEB-REVIEW CLI PORT=0 announces reachable actual port without Chrome', async t => {
  const child = spawn(process.execPath, [fileURLToPath(new URL('../server.js', import.meta.url))], {
    env:{...process.env, PORT:'0'}, stdio:['ignore','pipe','pipe'],
  });
  t.after(async () => { if (child.exitCode === null && child.signalCode === null) { child.kill(); await once(child, 'exit'); } });
  const line = await new Promise((resolve, reject) => {
    let buf = '';
    const timer = setTimeout(() => reject(new Error('startup timed out')), 5000);
    child.once('error', err => {clearTimeout(timer); reject(err);});
    child.once('exit', code => {clearTimeout(timer); reject(new Error(`startup exited ${code}`));});
    child.stdout.on('data', chunk => {
      buf += chunk;
      if (buf.includes('\n')) {clearTimeout(timer); resolve(buf);}
    });
  });
  const match = /^Gemini shim: (http:\/\/127\.0\.0\.1:[1-9]\d*\/v1)\n$/.exec(line);
  assert.ok(match, line);
  const response = await fetch(match[1] + '/models');
  assert.equal(response.status, 200);
  await response.text();
});
