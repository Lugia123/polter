// This function is serialized by the browser into its default isolated world.
// No page data is returned; only the HTTPS protocol and origin are checked.
export function setPageMarker(show) {
  if (location.protocol !== 'https:' || location.origin !== 'https://gemini.google.com') return 'wrong-origin';

  const key = '__polterWebAgentPageMarker';
  const existing = globalThis[key];
  if (!show) {
    existing?.remove();
    return 'removed';
  }
  if (existing?.node.isConnected) return 'shown';
  existing?.remove();
  if (!document.body) return 'unavailable';

  const node = document.createElement('div');
  node.id = 'polter-web-agent-page-marker';
  const shadow = node.attachShadow({ mode: 'closed' });
  const label = document.createElement('span');
  label.textContent = 'Polter Web Agent · 本页已标记，模型尚未接入';
  label.style.cssText = 'all:initial;display:block;font:650 13px/1.4 system-ui,sans-serif;color:#5b3fa8;background:#f0edf7;border:1px solid #d9d4e4;border-top:0;border-radius:0 0 12px 12px;padding:6px 12px;text-align:center;overflow-wrap:anywhere;';
  shadow.append(label);
  node.style.cssText = 'all:initial;position:fixed;top:0;left:50%;transform:translateX(-50%);max-width:90vw;z-index:1000;pointer-events:none;';
  const remove = () => {
    node.remove();
    globalThis.removeEventListener('pagehide', remove);
    globalThis.navigation?.removeEventListener('navigate', remove);
    delete globalThis[key];
  };
  document.body.append(node);
  globalThis[key] = { node, remove };
  globalThis.addEventListener('pagehide', remove);
  globalThis.navigation?.addEventListener('navigate', remove);
  return 'shown';
}

// This entry point is called only by the two trusted popup click handlers.
// Only the selected tab ID and URL origin are used; never inspect path or parameters.
export async function markSelectedTab(browser, show) {
  try {
    const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
    if (!Number.isInteger(tab?.id)) return 'unavailable';
    if (typeof tab.url !== 'string') return 'unavailable';
    const selected = new URL(tab.url);
    if (selected.protocol !== 'https:' || selected.origin !== 'https://gemini.google.com') return 'wrong-origin';
    const [result] = await browser.scripting.executeScript({
      target: { tabId: tab.id },
      func: setPageMarker,
      args: [show],
    });
    if (result?.result === 'wrong-origin') return 'wrong-origin';
    if (result?.result === (show ? 'shown' : 'removed')) return result.result;
  } catch {
    // Never expose a raw browser error (it may include a URL).
  }
  return 'unavailable';
}

export function bindPageMarker({ browser, showButton, removeButton, status }) {
  const messages = {
    shown: '已显示本页标记，模型尚未接入。',
    removed: '本页标记已移除（或原本没有标记）。',
    'wrong-origin': '仅支持官方 Gemini 页面，请选择该标签页后重试。',
    unavailable: '无法操作当前页面，请选择官方 Gemini 标签页并重新打开扩展后重试。',
  };
  let pending = false;
  for (const [button, show] of [[showButton, true], [removeButton, false]]) {
    button.addEventListener('click', async (event) => {
      if (!event.isTrusted || pending) return;
      pending = true;
      showButton.disabled = removeButton.disabled = true;
      try {
        status.textContent = messages[await markSelectedTab(browser, show)];
      } finally {
        pending = false;
        showButton.disabled = removeButton.disabled = false;
      }
    });
  }
}
