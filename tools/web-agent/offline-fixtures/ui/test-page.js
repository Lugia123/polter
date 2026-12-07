//! 本地合成测试页：只读渲染状态头。
//!
//! 这里不导入任何写入函数，不提供显示/移除/解绑/确认控件。
//! 状态头是否存在完全来自控制页用户确认后的 localStorage 状态。
//! 缺失/未知 worker 参数不回退到 A：没有精确匹配就不渲染任何状态头。
//! 已有状态头会在到期时由单次 setTimeout 失效，不依赖 storage 事件或轮询。

import { describeStatus } from '../src/model.js';
import { CODEC_WARNING_LABELS } from '../src/codec.js';
import { formatExpiresAt } from '../src/header-view.js';
import { createExpiryTimer } from '../src/expiry-timer.js';
import { buildTestPageView } from '../src/test-page-model.js';
import { STORAGE_KEY, readState } from '../src/ui-store.js';

const headerSlot = document.getElementById('header-slot');
const warningEl = document.getElementById('page-warning');
const bindingStatusEl = document.getElementById('binding-status');

const requestedWorker = new URLSearchParams(window.location.search).get('worker');
const expiryTimer = createExpiryTimer({ onExpire: () => render() });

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

function renderHeader(view) {
  const meta = el('dl', { class: 'polter-header-meta' }, [
    el('dt', { text: '任务别名' }),
    el('dd', { class: 'mono', text: view.taskAlias }),
    el('dt', { text: 'worker' }),
    el('dd', { text: view.workerLabel }),
    el('dt', { text: 'CLI 会话别名' }),
    el('dd', { class: 'mono', text: view.cliSessionAlias }),
    el('dt', { text: '到期时间' }),
    el('dd', { text: formatExpiresAt(view.expiresAt) }),
  ]);

  return el(
    'section',
    {
      class: 'polter-header',
      dataset: { polterHeader: 'local-synthetic' },
      attrs: {
        role: 'status',
        'aria-live': 'polite',
        'aria-label': 'Polter 本地合成状态头',
      },
    },
    [
      el('p', { class: 'polter-header-kicker', text: view.title }),
      el('div', { class: 'polter-header-head' }, [
        el('h2', { text: view.workerLabel }),
        el('span', {
          class: 'badge',
          dataset: { status: view.status },
          text: view.statusLabel,
        }),
      ]),
      el('p', { class: 'polter-header-notice', text: view.notice }),
      meta,
      el('p', {
        class: 'polter-header-actions-note',
        text: '此状态头只显示状态，不提供批准、解绑或授权动作。',
      }),
    ],
  );
}

function renderPlaceholder(binding, now) {
  const reason = binding
    ? `当前读取到的本地状态：${describeStatus(binding, now)}；状态头未显示。`
    : '当前没有读取到本地绑定状态。';
  return el('section', { class: 'panel' }, [
    el('h2', { text: '当前没有 Polter 状态头' }),
    el('p', {
      text: '请回到扩展控制页，勾选人工确认后点击「显示状态头」。本页不会自行显示或移除状态头。',
    }),
    el('p', { class: 'note', text: reason }),
  ]);
}

function renderNoMatch(view) {
  return el('section', { class: 'panel' }, [
    el('h2', { text: '未渲染任何 worker 状态头' }),
    el('p', { text: view.notice ?? '没有匹配到有效 worker。' }),
    el('p', {
      class: 'note',
      text: '本页不会回退到 Worker A；请从控制页打开带 ?worker=A 或 ?worker=B 的地址。',
    }),
  ]);
}

function updateWorkerLinks(workerId) {
  for (const link of document.querySelectorAll('[data-worker-link]')) {
    if (workerId !== null && link.dataset.workerLink === workerId) {
      link.setAttribute('aria-current', 'page');
    } else {
      link.removeAttribute('aria-current');
    }
  }
}

function render() {
  const loaded = readState({ now: Date.now() });
  const now = Date.now();
  const view = buildTestPageView({
    state: loaded.state,
    requestedWorker,
    now,
  });

  if (loaded.warning) {
    warningEl.hidden = false;
    warningEl.textContent = CODEC_WARNING_LABELS[loaded.warning];
  } else if (loaded.storageError) {
    warningEl.hidden = false;
    warningEl.textContent = 'localStorage 不可用：无法读取控制页的模拟状态。';
  } else {
    warningEl.hidden = true;
    warningEl.textContent = '';
  }

  if (view.ok && view.binding) {
    headerSlot.replaceChildren(
      view.header ? renderHeader(view.header) : renderPlaceholder(view.binding, now),
    );
    if (view.header) {
      expiryTimer.schedule(view.header.expiresAt);
    } else {
      expiryTimer.cancel();
    }
    bindingStatusEl.textContent = `读取到的本地状态：${describeStatus(
      view.binding,
      now,
    )}；状态头：${view.header ? '显示中' : '未显示'}。`;
  } else {
    headerSlot.replaceChildren(renderNoMatch(view));
    expiryTimer.cancel();
    bindingStatusEl.textContent =
      view.notice ?? '没有匹配到有效 worker；未读取或渲染任何 worker 绑定。';
  }

  updateWorkerLinks(view.ok ? view.workerId : null);
}

window.addEventListener('storage', (event) => {
  if (event.key !== null && event.key !== STORAGE_KEY) return;
  render();
});
window.addEventListener('focus', render);
document.addEventListener('visibilitychange', () => {
  if (!document.hidden) render();
});
window.addEventListener('pagehide', () => expiryTimer.cancel());

render();
