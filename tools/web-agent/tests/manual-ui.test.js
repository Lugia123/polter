import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const root = new URL('../../../plugins/web-agent/chrome-extension/', import.meta.url);
const html = readFileSync(new URL('workspace.html', root), 'utf8');
const entry = new URL('ui/manual.js', root);
let instance = 0;

// Minimal inert DOM fixture exercising the actual workspace entry's event handlers.
// It models only the DOM operations used here, not HTML parsing or browser behavior.
class Element {
  constructor(tag, text = '') {
    this.tag = tag;
    this.text = text;
    this.children = [];
    this.events = new Map();
    this.value = '';
    this.checked = false;
  }
  get textContent() { return this.text + this.children.map(c => c.textContent).join(''); }
  set textContent(text) { this.text = String(text); this.children = []; }
  append(...children) {
    for (const child of children) { child.parent = this; this.children.push(child); }
  }
  prepend(child) { child.parent = this; this.children.unshift(child); }
  replaceChildren(...children) { this.children = []; this.append(...children); }
  replaceWith(child) {
    const parent = this.parent;
    parent.children[parent.children.indexOf(this)] = child;
    child.parent = parent;
    this.parent = null;
  }
  addEventListener(event, fn) {
    if (!this.events.has(event)) this.events.set(event, []);
    this.events.get(event).push(fn);
  }
  emit(event) { for (const fn of this.events.get(event) ?? []) fn({ target: this }); }
  click() {
    if (this.type === 'checkbox') {
      this.checked = !this.checked;
      this.emit('input');
      this.emit('change');
    }
    this.emit('click');
  }
  select() { this.selected = true; }
  all(predicate) { return [...(predicate(this) ? [this] : []), ...this.children.flatMap(c => c.all(predicate))]; }
}

async function fixture(t) {
  const storage = new Map([['polter.synthetic.bindings.v1', 'P1']]);
  const downloads = [];
  const objects = new Map();
  const saved = { document: globalThis.document, window: globalThis.window, create: URL.createObjectURL, revoke: URL.revokeObjectURL };
  t.after(() => {
    if (saved.document === undefined) delete globalThis.document; else globalThis.document = saved.document;
    if (saved.window === undefined) delete globalThis.window; else globalThis.window = saved.window;
    URL.createObjectURL = saved.create;
    URL.revokeObjectURL = saved.revoke;
  });
  globalThis.window = { localStorage: {
    getItem: key => storage.get(key) ?? null,
    setItem: (key, value) => storage.set(key, value),
    removeItem: key => storage.delete(key),
  } };
  URL.createObjectURL = blob => {
    const ref = 'blob:fixture/' + objects.size;
    objects.set(ref, blob);
    return ref;
  };
  URL.revokeObjectURL = ref => objects.delete(ref);

  async function open() {
    // Actual HTML supplies the static IDs; generated card controls come from the real module.
    const elements = Object.fromEntries([...html.matchAll(/<(\w+)[^>]*\bid="([^"]+)"[^>]*>/g)].map(([,tag,id]) => [id,new Element(tag)]));
    elements['storage-confirm'].type = 'checkbox';
    elements.intent.value = '审核';
    globalThis.document = {
      getElementById: id => elements[id],
      createElement(tag) {
        const el = new Element(tag);
        if (tag === 'a') el.click = () => {
          assert.ok(objects.has(el.href), 'only a local Blob may be downloaded');
          downloads.push({ name: el.download, blob: objects.get(el.href) });
        };
        return el;
      },
    };
    // Fresh module evaluation models reopening the workspace; local storage is retained.
    await import(entry.href + '?fixture=' + instance++);
    return elements;
  }
  return { open, storage, downloads, objects };
}
const A = ['审阅甲', '3591', '审核', 'review-a'];
const B = ['设计乙', '3592', '设计', 'design-b'];
function createRecord(ui, [worker, task, intent, session]) {
  for (const [key, value] of Object.entries({ worker, task, intent, session })) ui[key].value = value;
  ui.create.click();
}
function card(ui, who) {
  const result = ui.records.all(el => el.tag === 'article' && el.children[0].textContent.startsWith(who + ' ·'));
  assert.equal(result.length, 1, 'expected one visible card for ' + who);
  return result[0];
}
function control(c, label) {
  const matched = c.all(el => el.tag === 'label' && el.textContent.startsWith(label));
  assert.equal(matched.length, 1, 'expected one control for ' + label);
  return matched[0].children[0];
}
function click(c, title) {
  const matched = c.all(el => el.tag === 'button' && el.textContent === title);
  assert.equal(matched.length, 1, 'expected one button for ' + title);
  matched[0].click();
}
function edit(c, label, value, event = 'input') {
  const el = control(c, label);
  el.value = value;
  el.emit(event);
}
const approveQuestion = '我确认确切内容';
const approveAnswer = '我已手工提交';
const approveTransition = '我确认下列状态操作';
const submitQuestion = '确认并生成交接文本';
const submitAnswer = '确认回答并生成回执';
function outputs(c) { return c.all(el => el.tag === 'textarea' && el.readOnly); }
function noOutput(c) { assert.equal(outputs(c).length, 0); }
function question(c, text) { edit(c, '待审文本', text); }
function reply(c, [worker, task, , session], text) {
  for (const [label, value] of [['再次核对 worker', worker], ['再次核对任务号', task], ['再次核对会话标签', session], ['粘贴实际回答', text]]) edit(c, label, value);
}
function send(c) { control(c, approveQuestion).click(); click(c, submitQuestion); }
function receive(c) { control(c, approveAnswer).click(); click(c, submitAnswer); }
function state(c, title) { control(c, approveTransition).click(); click(c, title); }

test('UI question confirmation invalidated on input and change; snapshot rejects unnoticed edit', async t => {
  const ui = await (await fixture(t)).open();
  createRecord(ui,A);
  const c = card(ui,A[0]);
  question(c,'原待审');
  click(c,submitQuestion);
  assert.match(ui.message.textContent,/需要人工确认/);
  noOutput(c);
  for (const event of ['input','change']) {
    control(c,approveQuestion).click();
    edit(c,'待审文本','修改待审 ' + event,event);
    assert.equal(control(c,approveQuestion).checked,false);
    click(c,submitQuestion);
    assert.match(ui.message.textContent,/需要人工确认/);
    noOutput(c);
  }
  control(c,approveQuestion).click();
  control(c,'待审文本').value = '未触发事件修改';
  click(c,submitQuestion);
  assert.match(ui.message.textContent,/需要人工确认/);
  assert.equal(control(c,approveQuestion).checked,false);
  noOutput(c);
  send(c);
  assert.match(outputs(card(ui,A[0]))[0].value,/未触发事件修改/);
});

test('UI answer rejects no consent, all edited binding fields and body, and wrong binding', async t => {
  const ui = await (await fixture(t)).open();
  createRecord(ui,A);
  question(card(ui,A[0]),'待审 A');
  send(card(ui,A[0]));
  const c = card(ui,A[0]);
  reply(c,A,'回答 A');
  click(c,submitAnswer);
  assert.match(ui.message.textContent,/需要人工确认/);
  assert.equal(outputs(c).length,1,'only the previously approved handoff is available');
  for (const [label, wrong, right] of [['再次核对 worker',B[0],A[0]],['再次核对任务号',B[1],A[1]],['再次核对会话标签',B[3],A[3]],['粘贴实际回答','改过回答','回答 A']]) {
    control(c,approveAnswer).click();
    edit(c,label,wrong);
    assert.equal(control(c,approveAnswer).checked,false,label);
    click(c,submitAnswer);
    assert.match(ui.message.textContent,/需要人工确认/);
    assert.equal(outputs(c).length,1);
    if (label !== '粘贴实际回答') {
      receive(c);
      assert.match(ui.message.textContent,/不匹配/);
      assert.equal(outputs(c).length,1);
    }
    edit(c,label,right,'change');
    assert.equal(control(c,approveAnswer).checked,false,label);
  }
  control(c,approveAnswer).click();
  control(c,'粘贴实际回答').value = '<b>最终回答</b>';
  click(c,submitAnswer);
  assert.match(ui.message.textContent,/需要人工确认/);
  assert.equal(outputs(c).length,1);
  receive(c);
  const completed = card(ui,A[0]);
  assert.match(outputs(completed)[0].value,/<b>最终回答<\/b>/);
  assert.match(completed.textContent,/用户已确认回答/);
});

test('UI interleaved A/B edit, handoff, answer, cancel and resume preserves other card', async t => {
  const ui = await (await fixture(t)).open();
  assert.match(ui.records.textContent,/暂无实际记录/);
  createRecord(ui,A);
  const a = card(ui,A[0]);
  question(a,'A 待审');
  control(a,approveQuestion).click();
  createRecord(ui,B);
  const b = card(ui,B[0]);
  question(b,'B 待审');
  control(b,approveQuestion).click();
  question(a,'A 最终待审');
  assert.equal(control(b,approveQuestion).checked,true);
  assert.equal(control(b,'待审文本').value,'B 待审');
  click(b,submitQuestion);
  send(a);
  const aReady = card(ui,A[0]);
  const bReady = card(ui,B[0]);
  assert.match(outputs(aReady)[0].value,/A 最终待审/);
  assert.match(outputs(bReady)[0].value,/B 待审/);
  reply(aReady,A,'A 回答');
  reply(bReady,B,'B 回答');
  control(bReady,approveAnswer).click();
  state(aReady,'取消');
  assert.equal(card(ui,B[0]),bReady);
  assert.equal(control(bReady,approveAnswer).checked,true);
  assert.equal(control(bReady,'粘贴实际回答').value,'B 回答');
  assert.equal(control(bReady,'再次核对会话标签').value,B[3]);
  noOutput(card(ui,A[0]));
  state(card(ui,A[0]),'恢复为新待确认交接');
  const resumed = card(ui,A[0]);
  assert.equal(control(resumed,'待审文本').value,'');
  assert.equal(control(resumed,approveQuestion).checked,false);
  click(bReady,submitAnswer);
  const bComplete = card(ui,B[0]);
  const bReceipt = outputs(bComplete)[0].value;
  assert.match(bReceipt,/B 回答/);
  assert.doesNotMatch(bReceipt,/A 回答|A 最终待审/);
  question(resumed,'A 新待审');
  send(resumed);
  reply(card(ui,A[0]),A,'A 新回答');
  receive(card(ui,A[0]));
  assert.equal(card(ui,B[0]),bComplete);
  assert.equal(outputs(bComplete)[0].value,bReceipt);
  assert.match(outputs(card(ui,A[0]))[0].value,/A 新回答/);
  state(card(ui,A[0]),'归档');
  noOutput(card(ui,A[0]));
  assert.equal(outputs(card(ui,B[0]))[0].value,bReceipt);
});

test('UI opt-in save/load/delete, reopen no replay, literal text and explicit download', async t => {
  const f = await fixture(t);
  const ui = await f.open();
  createRecord(ui,A);
  question(card(ui,A[0]),'待审 <普通文本>');
  send(card(ui,A[0]));
  reply(card(ui,A[0]),A,'回答 <b>普通文本</b>');
  receive(card(ui,A[0]));
  const a = card(ui,A[0]);
  // Save an additional pending handoff; neither phase may be replayed on reopen.
  createRecord(ui,B);
  question(card(ui,B[0]),'B 待审普通文本');
  send(card(ui,B[0]));
  const result = outputs(a)[0].value;
  assert.match(result,/回答 <b>普通文本<\/b>/);
  assert.equal(a.all(el => el.tag === 'b').length,0);
  assert.equal(f.downloads.length,0);
  click(a,'全选（请手工复制）');
  assert.equal(outputs(a)[0].selected,true);
  click(a,'下载纯文本回执');
  assert.equal(f.downloads.length,1);
  assert.equal(f.downloads[0].name,'manual-receipt.txt');
  assert.equal(f.downloads[0].blob.type,'text/plain;charset=utf-8');
  assert.equal(await f.downloads[0].blob.text(),result);
  assert.equal(f.objects.size,0);
  assert.equal(f.storage.size,1);
  ui.save.click();
  assert.match(ui.message.textContent,/请先确认/);
  assert.equal(f.storage.size,1);
  ui['storage-confirm'].click();
  ui.save.click();
  const raw = f.storage.get('polter.manual.metadata.v1');
  assert.ok(raw);
  assert.doesNotMatch(raw,/普通文本/);
  assert.equal(ui['storage-confirm'].checked,false);
  const reopened = await f.open();
  assert.match(reopened.records.textContent,/暂无实际记录/);
  reopened.load.click();
  assert.match(reopened.message.textContent,/请先确认/);
  assert.match(reopened.records.textContent,/暂无实际记录/);
  reopened['storage-confirm'].click();
  reopened.load.click();
  const archived = card(reopened,A[0]);
  assert.match(archived.textContent,/已归档/);
  noOutput(archived);
  assert.doesNotMatch(archived.textContent,/普通文本/);
  const pending = card(reopened,B[0]);
  assert.match(pending.textContent,/已归档/);
  noOutput(pending);
  state(pending,'恢复为新待确认交接');
  assert.equal(control(card(reopened,B[0]),'待审文本').value,'');
  noOutput(card(reopened,B[0]));
  reopened.delete.click();
  assert.ok(f.storage.has('polter.manual.metadata.v1'));
  reopened['storage-confirm'].click();
  reopened.delete.click();
  assert.equal(f.storage.has('polter.manual.metadata.v1'),false);
  assert.equal(f.storage.get('polter.synthetic.bindings.v1'),'P1');
  assert.match((await f.open()).records.textContent,/暂无实际记录/);
});
