import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const root = new URL('../../../plugins/web-agent/ui/', import.meta.url);
const html = readFileSync(new URL('index.html', root), 'utf8');
const script = readFileSync(new URL('index.js', root), 'utf8');

async function render({polter, browserLanguage}) {
  const properties = {};
  const calls = [];
  const node = {textContent:'English', getAttribute(name) {
    assert.equal(name, 'data-zh-hans'); return '中文';
  }};
  const document = {
    documentElement: {lang:'en', style:{setProperty(name, value) { properties[name] = value; }}},
    title:'Web Agent · Configuration',
    querySelectorAll(selector) { calls.push(selector); return [node]; },
  };
  await vm.runInNewContext(script, {window:{polter}, navigator:{language:browserLanguage}, document});
  return {document, properties, node, calls};
}

test('settings page honors the host locale and menu font, not the WebView locale', async () => {
  let reads = 0;
  const zh = await render({
    browserLanguage:'en-US',
    polter:{settings:async () => { reads++; return {presentation:{
      locales:['zh-Hani','zh-Hans','zh-CN','zh'],font:{ui:'Microsoft YaHei UI'},size:{body:18,min:18}
    }}; }},
  });
  assert.equal(reads,1);
  assert.equal(zh.document.documentElement.lang,'zh-Hans');
  assert.equal(zh.node.textContent,'中文');
  assert.deepEqual(zh.properties, {
    '--polter-ui-font':'"Microsoft YaHei UI"', '--polter-body-size':'18px', '--polter-min-size':'18px',
  });
  const en = await render({browserLanguage:'zh-CN',polter:{settings:async()=>({presentation:{locales:['en-US','en']}})}});
  assert.equal(en.document.documentElement.lang,'en');
  assert.equal(en.node.textContent,'English');
  assert.deepEqual(en.calls,[]);
});

test('legacy preview uses its look metadata and browser language, without settings calls', async () => {
  const preview = await render({browserLanguage:'zh-CN',polter:{look:async()=>({font:{ui:'System UI'},size:{body:20,min:19}})}});
  assert.equal(preview.document.documentElement.lang,'zh-Hans');
  assert.equal(preview.properties['--polter-min-size'],'19px');
  const failed = await render({browserLanguage:'zh-CN',polter:{settings:async()=>{throw Error('unavailable');}}});
  assert.equal(failed.document.documentElement.lang,'en');
});

test('fallback copy distinguishes unconfirmed from a failed connection and never uses smaller font styles', () => {
  assert.match(html, /未确认表示没有有效的检测证据：可能尚未检测，也可能因检测失败/);
  assert.match(html, /Not connected means an attempted probe failed/);
  assert.match(html, /font-size:max\(1rem,var\(--polter-body-size,1rem\),var\(--polter-min-size,1rem\)\)/);
  assert.match(html, /small,\.hint\{font-size:1rem/);
  assert.doesNotMatch(html, /font-size:\s*(?:[0-9.]+px|0\.)/);
  assert.match(html, /<details><summary/);
  assert.doesNotMatch(html, /<details\s+open/);
});
