import { test } from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createShim, listen, MAX_PROMPT_CHARS } from '../server.js';
import { driveGemini, isGeminiApp } from '../driver-applescript.js';

async function fixture(t, driver) {
  const server = listen(createShim(driver), 0);
  await once(server, 'listening');
  t.after(() => new Promise(resolve => server.close(resolve)));
  assert.equal(server.address().address, '127.0.0.1');
  const base = `http://127.0.0.1:${server.address().port}/v1`;
  return {
    models: () => fetch(base + '/models'),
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
  ['no-tab',503], ['not-logged-in',401], ['timeout',504],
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

test('enumeration selects real tab-delimited IDs and continues through polling', async () => {
  const calls = [];
  const replies = [
    '123\t456\thttps://example.com/\n311003116\t311004051\thttps://gemini.google.com/u/2/app/761fda98788ed26e?pageId=none\n',
    'started',
    JSON.stringify({state:'done', result:{text:'fake reply'}}),
    'true',
  ];
  const result = await driveGemini('hello', {run: async (file, args) => {
    calls.push({file, args});
    return {stdout: replies.shift()};
  }});
  assert.deepEqual(result, {text:'fake reply'});
  assert.equal(calls.length, 4);
  for (const {file, args} of calls.slice(1)) {
    assert.equal(file, '/usr/bin/osascript');
    assert.deepEqual(args.slice(2, 4), ['311003116', '311004051']);
  }
  assert.equal(calls[1].args.at(-1), 'yes');
});

test('literal tab separators and malformed IDs never reach execution', async () => {
  let calls = 0;
  const result = await driveGemini('hello', {run: async () => {
    ++calls;
    return {stdout: [
      '311003116tab311004051tabhttps://gemini.google.com/u/2/app/761fda98788ed26e?pageId=none',
      'not-a-window-id\t311004051\thttps://gemini.google.com/app',
    ].join('\n')};
  }});
  assert.deepEqual(result, {error:'no-tab'});
  assert.equal(calls, 1);
});

test('enumeration script never concatenates bare Chrome tab terminology', async () => {
  let script;
  await driveGemini('hello', {run: async (_file, args) => {
    script = args[1];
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
