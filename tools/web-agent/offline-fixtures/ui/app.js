//! 控制页（扩展页面）的 DOM 接线。
//!
//! 这里只负责渲染纯函数状态机、收集用户显式确认、把状态写入 localStorage。
//! 不读取网页、不联网、不调用剪贴板 API、不提供发送或 CLI 动作。

import {
  ERROR_LABELS,
  WORKER_IDS,
  applyAction,
  describeActions,
  describeStatus,
  getBinding,
  isExpired,
} from '../src/model.js';
import { CODEC_WARNING_LABELS } from '../src/codec.js';
import {
  FIXTURE_ERROR_LABELS,
  SYNTHETIC_FIXTURES,
  buildHandoffCard,
} from '../src/fixture.js';
import { formatExpiresAt } from '../src/header-view.js';
import { STORAGE_KEY, readState, writeState } from '../src/ui-store.js';
import {
  PROBE_NOTICE,
  bindProbeButton,
  createChromeTransport,
  describeProbeResult,
  describeProbeStart,
} from '../../../../plugins/web-agent/chrome-extension/src/probe.js';

const MAX_LOG_ENTRIES = 20;

let state = null;
let selectedFixtureId = null;
let persistenceWarning = '';
const workerMessages = new Map();
const eventEntries = [];

const workersEl = document.getElementById('workers');
const storeWarningEl = document.getElementById('store-warning');
const testLinksEl = document.getElementById('test-links');
const eventLogEl = document.getElementById('event-log');

const fixtureSelect = document.getElementById('fixture-select');
const loadFixtureButton = document.getElementById('load-fixture');
const fixtureText = document.getElementById('fixture-text');
const selectTextButton = document.getElementById('select-text');
const clearTextButton = document.getElementById('clear-text');
const sourceNote = document.getElementById('source-note');
const fixtureConfirm = document.getElementById('fixture-confirm');
const buildCardButton = document.getElementById('build-card');
const fixtureError = document.getElementById('fixture-error');
const handoffCard = document.getElementById('handoff-card');
const handoffTitle = document.getElementById('handoff-title');
const handoffMeta = document.getElementById('handoff-meta');
const handoffText = document.getElementById('handoff-text');
const selectCardTextButton = document.getElementById('select-card-text');

function el(tag, props = {}, children = []) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(props)) {
    if (value === null || value === undefined) continue;
    if (key === 'class') node.className = value;
    else if (key === 'text') node.textContent = value;
    else if (key === 'dataset') {
      for (const [dataKey, dataValue] of Object.entries(value)) {
        node.dataset[dataKey] = dataValue;
      }
    } else if (key === 'attrs') {
      for (const [attrKey, attrValue] of Object.entries(value)) {
        node.setAttribute(attrKey, attrValue);
      }
    } else if (key === 'on') {
      for (const [eventName, handler] of Object.entries(value)) {
        node.addEventListener(eventName, handler);
      }
    } else if (key in node) {
      node[key] = value;
    } else {
      node.setAttribute(key, value);
    }
  }
  for (const child of children) {
    if (child === null || child === undefined) continue;
    node.append(child instanceof Node ? child : document.createTextNode(String(child)));
  }
  return node;
}

function showStoreWarning(message) {
  persistenceWarning = message ?? '';
  storeWarningEl.hidden = persistenceWarning.length === 0;
  storeWarningEl.textContent = persistenceWarning;
}

function addEvent(workerId, actionLabel, resultText) {
  const time = new Date().toLocaleTimeString('zh-CN', { hour12: false });
  eventEntries.unshift(`${time} · Worker ${workerId} · ${actionLabel} · ${resultText}`);
  if (eventEntries.length > MAX_LOG_ENTRIES) eventEntries.length = MAX_LOG_ENTRIES;
  renderEvents();
}

function renderEvents() {
  if (eventEntries.length === 0) {
    eventLogEl.replaceChildren(el('li', { text: '尚无动作。' }));
    return;
  }
  eventLogEl.replaceChildren(...eventEntries.map((entry) => el('li', { text: entry })));
}

function renderWorkerCard(workerId, binding, now) {
  const statusBadge = el('span', {
    class: 'badge',
    dataset: { status: binding.status },
    text: describeStatus(binding, now),
  });

  const meta = el('dl', { class: 'meta' }, [
    el('dt', { text: '任务别名' }),
    el('dd', { class: 'mono', text: binding.taskAlias }),
    el('dt', { text: 'CLI 会话别名' }),
    el('dd', { class: 'mono', text: binding.cliSessionAlias }),
    el('dt', { text: '到期时间' }),
    el('dd', { text: formatExpiresAt(binding.expiresAt) }),
    el('dt', { text: '状态头' }),
    el('dd', {
      text: binding.headerVisible
        ? '已请求显示（只在本扩展的本地合成测试页）'
        : '未显示',
    }),
    el('dt', { text: '过期' }),
    el('dd', { text: isExpired(binding, now) ? '是（需要重新核对）' : '否' }),
  ]);

  const confirmId = `confirm-${workerId}`;
  const confirmInput = el('input', {
    id: confirmId,
    type: 'checkbox',
    dataset: { role: 'confirm' },
  });
  const confirmLabel = el('label', { class: 'check', attrs: { for: confirmId } }, [
    confirmInput,
    el('span', { text: '我确认以上是模拟状态，并主动执行所选动作。' }),
  ]);

  const actionRow = el('div', { class: 'button-row' });
  for (const action of describeActions(binding, now)) {
    const dataset = { action: action.action };
    if (action.status) dataset.status = action.status;
    const isPrimary = action.action === 'show_header';
    actionRow.append(
      el('button', {
        class: isPrimary ? 'button primary' : 'button',
        type: 'button',
        text: action.label,
        dataset,
      }),
    );
  }

  const message = workerMessages.get(workerId);
  const messageEl = el('p', {
    class: 'worker-message',
    dataset: { kind: message?.kind ?? '' },
    text: message?.text ?? '',
  });

  const testLink = el('a', {
    href: `test-page.html?worker=${workerId}`,
    target: '_blank',
    rel: 'noopener',
    text: `打开 Worker ${workerId} 的本地合成测试页`,
  });

  return el('article', { class: 'worker-card', dataset: { worker: workerId } }, [
    el('div', { class: 'worker-card-head' }, [
      el('h3', { text: binding.label }),
      statusBadge,
    ]),
    meta,
    messageEl,
    confirmLabel,
    actionRow,
    el('div', { class: 'worker-links' }, [
      testLink,
      el('span', {
        class: 'note',
        text: '状态头 DOM 不提供解绑或确认动作。',
      }),
    ]),
  ]);
}

function renderWorkers() {
  const now = Date.now();
  const cards = [];
  for (const workerId of WORKER_IDS) {
    const binding = getBinding(state, workerId);
    if (binding) cards.push(renderWorkerCard(workerId, binding, now));
  }
  workersEl.replaceChildren(...cards);
}

function renderTestLinks() {
  const links = [];
  for (const workerId of WORKER_IDS) {
    const binding = getBinding(state, workerId);
    if (!binding) continue;
    const statusText = binding.headerVisible ? '当前已请求显示状态头' : '当前无状态头';
    links.push(
      el('span', { class: 'note' }, [
        el('a', {
          href: `test-page.html?worker=${workerId}`,
          target: '_blank',
          rel: 'noopener',
          text: `Worker ${workerId} 本地合成测试页`,
        }),
        document.createTextNode(`（${statusText}）`),
      ]),
    );
  }
  testLinksEl.replaceChildren(...links);
}

function persistCurrentState() {
  if (!state) return;
  const saved = writeState(state);
  if (!saved) {
    showStoreWarning('localStorage 不可用：状态只存在当前页面内存，本地合成测试页无法同步。');
  } else if (persistenceWarning) {
    showStoreWarning('');
  }
}

function handleWorkerAction(event) {
  const button = event.target.closest('button[data-action]');
  if (!button || !workersEl.contains(button)) return;

  const card = button.closest('[data-worker]');
  const workerId = card?.dataset.worker;
  if (!workerId) return;

  const confirmInput = card.querySelector('input[data-role="confirm"]');
  const actionLabel = button.textContent ?? button.dataset.action;
  const result = applyAction(state, workerId, button.dataset.action, {
    now: Date.now(),
    confirmed: Boolean(confirmInput?.checked),
    status: button.dataset.status,
  });

  if (!result.ok) {
    const reason = ERROR_LABELS[result.error] ?? `动作失败：${result.error}`;
    workerMessages.set(workerId, { text: reason, kind: 'error' });
    addEvent(workerId, actionLabel, `失败：${reason}`);
    renderWorkers();
    return;
  }

  state = result.state;
  persistCurrentState();
  workerMessages.set(workerId, { text: `${actionLabel}：成功。`, kind: 'success' });
  addEvent(workerId, actionLabel, '成功');
  renderWorkers();
  renderTestLinks();
}

function loadFixtureIntoTextarea() {
  const fixture = SYNTHETIC_FIXTURES.find((item) => item.id === fixtureSelect.value);
  if (!fixture) return;
  fixtureText.value = fixture.text;
  selectedFixtureId = fixture.id;
  sourceNote.textContent = `已载入固定合成夹具：${fixture.label}`;
  fixtureError.textContent = '';
  handoffCard.hidden = true;
}

function markManualText() {
  selectedFixtureId = null;
  sourceNote.textContent = '手动文本（未使用固定夹具）';
  fixtureError.textContent = '';
}

function clearFixtureText() {
  fixtureText.value = '';
  selectedFixtureId = null;
  fixtureConfirm.checked = false;
  sourceNote.textContent = '尚未载入文本';
  fixtureError.textContent = '';
  handoffCard.hidden = true;
}

function selectAllIn(element) {
  element.focus();
  element.select();
}

function buildCard() {
  const result = buildHandoffCard({
    source: selectedFixtureId ? 'fixture' : 'manual',
    fixtureId: selectedFixtureId,
    text: fixtureText.value,
    confirmed: fixtureConfirm.checked,
    now: Date.now(),
  });

  if (!result.ok) {
    fixtureError.textContent = FIXTURE_ERROR_LABELS[result.error] ?? `夹具错误：${result.error}`;
    handoffCard.hidden = true;
    return;
  }

  const card = result.card;
  fixtureError.textContent = '';
  handoffTitle.textContent = card.label;
  handoffMeta.textContent = [
    `来源：${card.source === 'fixture' ? '固定合成夹具' : '手动输入'}`,
    `长度 ${card.length} 字符`,
    `分类 ${card.classification}`,
    '只存在当前页面内存',
  ].join(' · ');
  handoffText.value = card.text;
  handoffCard.hidden = false;
}

function initFixture() {
  for (const fixture of SYNTHETIC_FIXTURES) {
    fixtureSelect.append(el('option', { value: fixture.id, text: fixture.label }));
  }

  loadFixtureButton.addEventListener('click', loadFixtureIntoTextarea);
  fixtureText.addEventListener('input', markManualText);
  selectTextButton.addEventListener('click', () => selectAllIn(fixtureText));
  clearTextButton.addEventListener('click', clearFixtureText);
  buildCardButton.addEventListener('click', buildCard);
  selectCardTextButton.addEventListener('click', () => selectAllIn(handoffText));
}

// 探测只在用户点击时发生：bindProbeButton 注册时不会调用 runProbe。
function initProbe() {
  const button = document.getElementById('probe-button');
  const statusEl = document.getElementById('probe-status');
  const detailEl = document.getElementById('probe-detail');
  if (!button || !statusEl || !detailEl) return;

  detailEl.textContent = PROBE_NOTICE;

  const renderProbeView = (view) => {
    statusEl.hidden = false;
    statusEl.dataset.state = view.state;
    statusEl.textContent = view.label;
    detailEl.textContent = view.detail;
  };

  bindProbeButton({
    button,
    transport: createChromeTransport(),
    // 点击即进入「探测中」；结果（含固定超时后的「不可用」）由 onResult 覆盖。
    onStart: () => renderProbeView(describeProbeStart()),
    onResult: (result) => renderProbeView(describeProbeResult(result)),
  });
}

function refreshFromStorage() {
  const loaded = readState({ now: Date.now() });
  if (loaded.warning) {
    showStoreWarning(CODEC_WARNING_LABELS[loaded.warning]);
  } else if (loaded.storageError) {
    showStoreWarning('localStorage 不可用：状态只存在当前页面内存，本地合成测试页无法同步。');
  } else if (persistenceWarning) {
    showStoreWarning('');
  }

  const next = loaded.state;
  if (JSON.stringify(next) === JSON.stringify(state)) return;
  state = next;
  renderWorkers();
  renderTestLinks();
}

function init() {
  initFixture();
  initProbe();
  renderEvents();

  const loaded = readState({ now: Date.now() });
  state = loaded.state;

  if (loaded.warning) {
    showStoreWarning(CODEC_WARNING_LABELS[loaded.warning]);
  } else if (loaded.storageError) {
    showStoreWarning('localStorage 不可用：状态只存在当前页面内存，本地合成测试页无法同步。');
  } else {
    const saved = writeState(state);
    if (!saved) {
      showStoreWarning('localStorage 不可用：状态只存在当前页面内存，本地合成测试页无法同步。');
    }
  }

  workersEl.addEventListener('click', handleWorkerAction);
  window.addEventListener('storage', (event) => {
    if (event.key !== null && event.key !== STORAGE_KEY) return;
    refreshFromStorage();
  });
  window.addEventListener('focus', refreshFromStorage);
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden) refreshFromStorage();
  });

  renderWorkers();
  renderTestLinks();
}

init();
