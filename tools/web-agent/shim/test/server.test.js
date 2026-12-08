import { test } from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createShim, listen } from '../server.js';
import { driveGemini, isGeminiApp } from '../driver-applescript.js';

async function fixture(t, driver) {
  const server = listen(createShim(driver), 0);
  await once(server, 'listening');
  t.after(() => new Promise(resolve => server.close(resolve)));
  assert.equal(server.address().address, '127.0.0.1');
  const base = `http://127.0.0.1:${server.address().port}/v1`;
  return {
    models: () => fetch(base + '/models'),
    complete: (messages = [{role:'user', content:'hello'}], headers = {}) =>
      fetch(base + '/chat/completions', {
        method:'POST', headers: {'Content-Type':'application/json', ...headers},
        body: JSON.stringify({messages}),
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

test('models and completion use the last user message', async t => {
  const api = await fixture(t, async prompt => {
    assert.equal(prompt, '最后一句');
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
