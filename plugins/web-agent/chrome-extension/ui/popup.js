//! popup 只读概览：展示两个模拟 worker 的状态，并链接到完整控制页。
//! popup 不修改状态、不读取网页、不联网。

import { WORKER_IDS, describeStatus, getBinding } from '../src/model.js';
import { CODEC_WARNING_LABELS } from '../src/codec.js';
import { STORAGE_KEY, readState } from '../src/ui-store.js';

const listEl = document.getElementById('popup-status-list');
const warningEl = document.getElementById('popup-warning');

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

function render() {
  const loaded = readState({ now: Date.now() });
  const now = Date.now();

  if (loaded.warning) {
    warningEl.hidden = false;
    warningEl.textContent = CODEC_WARNING_LABELS[loaded.warning];
  } else if (loaded.storageError) {
    warningEl.hidden = false;
    warningEl.textContent = 'localStorage 不可用：popup 只能显示初始模拟状态。';
  } else {
    warningEl.hidden = true;
    warningEl.textContent = '';
  }

  const rows = [];
  for (const workerId of WORKER_IDS) {
    const binding = getBinding(loaded.state, workerId);
    if (!binding) continue;
    rows.push(
      el('div', { class: 'popup-worker' }, [
        el('div', {}, [
          el('strong', { text: binding.label }),
          el('div', {
            class: 'popup-meta',
            text: `${binding.taskAlias} · CLI ${binding.cliSessionAlias}`,
          }),
          el('a', {
            href: `test-page.html?worker=${workerId}`,
            target: '_blank',
            rel: 'noopener',
            text: '本地合成测试页',
          }),
        ]),
        el('span', {
          class: 'badge',
          dataset: { status: binding.status },
          text: describeStatus(binding, now),
        }),
      ]),
    );
  }
  listEl.replaceChildren(...rows);
}

window.addEventListener('storage', (event) => {
  if (event.key !== null && event.key !== STORAGE_KEY) return;
  render();
});

render();
