import test from 'node:test';
import assert from 'node:assert/strict';
import { diagnoseHostRequest, requestID } from '../../../plugins/web-agent/chrome-extension/src/host-diagnostic.js';
import { createChromeTransport, runProbe, currentExtensionMatches, currentExtensionVersion, EXTENSION_ID } from '../../../plugins/web-agent/chrome-extension/src/probe.js';

const id = 'd3024d08-c3aa-44f3-9ef3-716d14da4645';
const request = '#request=' + id;
const version = '0.4.2';
const result = state => '#result=' + id + ':' + state + ':' + version;

test('host diagnostic matches only a canonical fresh request and expected extension ID', async () => {
  assert.equal(requestID(request), id);
  for (const fragment of ['', request + '&other=value', result('ready'), request.toUpperCase(), request + ':probing', request + '\n']) {
    let sent = 0;
    assert.equal(await diagnoseHostRequest({
      fragment, identityMatches: () => true, extensionVersion: () => version,
      probe: () => { sent++; }, reply: () => { sent++; },
    }), false);
    assert.equal(sent, 0);
  }
  let calls = 0;
  assert.equal(await diagnoseHostRequest({
    fragment: request, identityMatches: () => currentExtensionMatches({runtime:{id:'other'}}), extensionVersion: () => version,
    probe: () => { calls++; }, reply: () => { calls++; },
  }), false);
  assert.equal(calls, 0);
});

test('host diagnostic publishes independent extension response then actual fixed Native Host result', async () => {
  const messages = [];
  const replies = [];
  const browser = {runtime: {
    id: EXTENSION_ID,
    getManifest: () => ({version}),
    sendNativeMessage(host, request, callback) {
      messages.push([host, request]);
      callback(request.type === 'version'
        ? {protocol:1,version:'0.1.0'} : {protocol:1,status:'not-connected'});
    },
  }};
  assert.equal(await diagnoseHostRequest({
    fragment: request, identityMatches: () => currentExtensionMatches(browser),
    extensionVersion: () => currentExtensionVersion(browser),
    probe: () => runProbe(createChromeTransport({chromeApi:browser})),
    reply: value => replies.push(value),
  }), true);
  assert.deepEqual(messages, [
    ['com.polter.gemini_web.probe', {type:'version'}],
    ['com.polter.gemini_web.probe', {type:'status'}],
  ]);
  assert.deepEqual(replies, [result('probing'), result('ready')]);
});

test('host diagnostic reports failed or unknown host result without claiming host connected', async () => {
  for (const [probe, expected] of [
    [async () => ({state:'not_connected'}), 'not_connected'],
    [async () => ({state:'incompatible'}), 'incompatible'],
    [async () => ({state:'unavailable'}), 'unavailable'],
    [async () => ({state:'made-up:secret'}), 'unavailable'],
    [async () => { throw Error('private detail'); }, 'unavailable'],
  ]) {
    const replies = [];
    await diagnoseHostRequest({fragment:request, identityMatches:()=>true, extensionVersion:()=>version, probe, reply:value=>replies.push(value)});
    assert.deepEqual(replies,[result('probing'),result(expected)]);
  }
});


test('host diagnostic refuses invalid extension version without probing', async () => {
  for (const version of [undefined, '1.65536', '01.2', '1.2.3.4.5', '0.4.2\n', '1:ready']) {
    let calls = 0;
    assert.equal(await diagnoseHostRequest({
      fragment: request, identityMatches: () => true, extensionVersion: () => version,
      probe: () => { calls++; }, reply: () => { calls++; },
    }), false);
    assert.equal(calls, 0);
  }
});


test('actual extension diagnostic entry replaces its own fragment and ignores a changed request', async t => {
  const root = new URL('../../../plugins/web-agent/chrome-extension/', import.meta.url);
  const previous = {window:globalThis.window, document:globalThis.document, chrome:globalThis.chrome};
  t.after(() => {
    for (const [key, value] of Object.entries(previous)) {
      if (value === undefined) delete globalThis[key]; else globalThis[key] = value;
    }
  });
  const location = { hash:request };
  const replacements = [];
  const status = {textContent:''};
  const calls = [];
  globalThis.window = { location, history: {replaceState(state, title, fragment) {
    assert.equal(state, null); assert.equal(title, ''); replacements.push(fragment); location.hash = fragment;
  }}};
  globalThis.document = {getElementById: id => { assert.equal(id, 'diagnostic-result'); return status; }};
  globalThis.chrome = {runtime:{id:EXTENSION_ID, getManifest:()=>({version}), sendNativeMessage(host, request, callback) {
    calls.push({request, callback});
  }}};
  await import(new URL('ui/host-diagnostic.js?entry=1', root));
  assert.deepEqual(replacements, [result('probing')]);
  assert.deepEqual(calls.map(c=>c.request), [{type:'version'}]);
  calls[0].callback({protocol:1, version:'0.1.0'});
  await new Promise(resolve=>setImmediate(resolve));
  assert.deepEqual(calls.map(c=>c.request), [{type:'version'}, {type:'status'}]);
  location.hash = '#unrelated';
  calls[1].callback({protocol:1, status:'not-connected'});
  await new Promise(resolve=>setImmediate(resolve));
  assert.deepEqual(replacements,[result('probing')]);
  assert.equal(location.hash,'#unrelated');
});

test('extension completion reports a locally recorded result, not host receipt', async t => {
  const root = new URL('../../../plugins/web-agent/chrome-extension/', import.meta.url);
  const previous = {window:globalThis.window, document:globalThis.document, chrome:globalThis.chrome};
  t.after(() => {
    for (const [key, value] of Object.entries(previous)) {
      if (value === undefined) delete globalThis[key]; else globalThis[key] = value;
    }
  });
  const location = {hash:request};
  const status = {textContent:''};
  globalThis.window = {location, history:{replaceState(_state, _title, fragment) { location.hash = fragment; }}};
  globalThis.document = {getElementById: () => status};
  globalThis.chrome = {runtime:{id:EXTENSION_ID, getManifest:()=>({version}), sendNativeMessage(_host, query, callback) {
    callback(query.type === 'version' ? {protocol:1, version:'0.1.0'} : {protocol:1, status:'not-connected'});
  }}};
  await import(new URL('ui/host-diagnostic.js?entry=completed', root));
  await new Promise(resolve=>setImmediate(resolve));
  assert.equal(location.hash, result('ready'));
  assert.equal(status.textContent, '检测结束，本诊断页已记录结果；是否收到请在 Polter 中确认。');
});
