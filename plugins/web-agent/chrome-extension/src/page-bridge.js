// Serialized into the isolated world by the explicit popup click only.
export async function runPageBridge(action, message, timeoutMs = 120000, quietMs = 2500) {
  const fail = (error, candidates = []) => ({ error, candidates });
  const allowedOrigin = 'https://gemini.google.com';
  const appPath = /^\/(?:u\/\d+\/)?app(?:\/|$)/;
  const inApp = url => url.protocol === 'https:' && url.origin === allowedOrigin && appPath.test(url.pathname);
  if (location.protocol !== 'https:' || location.origin !== allowedOrigin) return fail('page-changed');
  if (!appPath.test(location.pathname)) return fail('wrong-page');
  const inputSelectors = ['rich-textarea .ql-editor[role="textbox"]', 'rich-textarea [contenteditable="true"]', '.ql-editor[contenteditable="true"]', '[contenteditable="true"][role="textbox"]', 'textarea', '[contenteditable="true"]'];
  const sendSelectors = ['button.send-button', 'button[aria-label="Send message"]', 'button[aria-label="Send"]', 'button[aria-label="发送消息"]', 'button[aria-label="发送"]'];
  const answerSelectors = ['model-response message-content', 'model-response .model-response-text', 'model-response .markdown', 'model-response', '[data-message-author-role="assistant"]', '.model-response-text'];
  const busySelectors = ['button[aria-label="Stop response"]', 'button[aria-label="Stop generating"]', 'button[aria-label="停止回答"]', 'button.stop-button', 'model-response[aria-busy="true"]'];
  const visible = node => node.getClientRects().length > 0 && !node.closest('[hidden], [aria-hidden="true"]');
  const find = selectors => selectors.flatMap(selector => [...document.querySelectorAll(selector)]).find(visible);
  const answer = () => {
    // Prefer the body of the latest response, not the wrapper ("Gemini said").
    const latest = [...document.querySelectorAll('model-response')].filter(visible).at(-1);
    if (latest) {
      for (const selector of ['message-content', '.model-response-text', '.markdown']) {
        const body = [...latest.querySelectorAll(selector)].filter(visible).at(-1);
        if (body) return body;
      }
      return latest;
    }
    for (const selector of answerSelectors) {
      const nodes = [...document.querySelectorAll(selector)].filter(visible);
      if (nodes.length) return nodes.at(-1);
    }
    return null;
  };
  const summary = () => [...document.querySelectorAll('textarea, [contenteditable], button, [role="textbox"], model-response, message-content, [aria-busy]')]
    .filter(visible).slice(0, 40).map(node => ({
      tag: node.tagName, role: node.getAttribute('role'), ariaLabel: (node.getAttribute('aria-label') ?? '').slice(0, 80),
      className: String(node.getAttribute('class') ?? '').slice(0, 80),
    }));
  const blocked = () => find(['iframe[title*="reCAPTCHA"]', '[data-sitekey]', '[role="alert"][data-error-code="429"]']);
  if (blocked()) return fail('blocked', summary());
  if (find(['a[href^="https://accounts.google.com/ServiceLogin"]', 'a[href^="https://accounts.google.com/signin"]']) && !find(inputSelectors)) return fail('not-logged-in', summary());
  const prior = answer();
  if (action === 'capture') return prior?.textContent.trim() ? { text: prior.textContent.trim() } : fail('no-answer', summary());
  if (action !== 'send' || typeof message !== 'string' || !message.trim()) return fail('empty-message');
  const input = find(inputSelectors);
  if (!input) return fail('no-input', summary());
  if (find(busySelectors)) return fail('busy', summary());
  const initialText = prior?.textContent ?? '';

  return new Promise(resolve => {
    let observer, deadline, timer, done = false, clicked = false, lastNode, lastText;
    const finish = result => {
      if (done) return;
      done = true;
      observer?.disconnect();
      clearTimeout(deadline);
      clearTimeout(timer);
      globalThis.removeEventListener('pagehide', pagehide);
      globalThis.navigation?.removeEventListener('navigate', navigate);
      resolve(result);
    };
    const pagehide = () => finish(fail('page-changed'));
    const navigate = event => {
      // A same-document /app -> /app/<conversation> transition is expected.
      // The actual document unloading is handled separately by pagehide.
      try {
        if (!inApp(new URL(event.destination.url))) pagehide();
      } catch {
        if (!inApp(location)) pagehide();
      }
    };
    const inspect = () => {
      if (done) return;
      if (!inApp(location)) return pagehide();
      if (blocked()) return finish(fail('blocked', summary()));
      if (!clicked) {
        if (find(busySelectors)) return finish(fail('busy', summary()));
        const send = find(sendSelectors);
        if (!send || send.disabled || send.getAttribute('aria-disabled') === 'true') return;
        clicked = true;
        send.click();
      }
      if (done) return;
      const node = answer();
      const text = node?.textContent ?? '';
      if (!node || !text.trim() || (node === prior && text === initialText) || find(busySelectors)) {
        clearTimeout(timer);
        lastNode = lastText = undefined;
        return;
      }
      if (node === lastNode && text === lastText) return;
      clearTimeout(timer);
      lastNode = node;
      lastText = text;
      timer = setTimeout(() => {
        if (!inApp(location)) return pagehide();
        if (blocked()) return finish(fail('blocked', summary()));
        // Recheck in case the response changed without a delivered mutation.
        if (answer() !== node || node.textContent !== text || find(busySelectors)) {
          lastNode = lastText = undefined;
          return inspect();
        }
        finish({ text: text.trim() });
      }, quietMs);
    };
    globalThis.addEventListener('pagehide', pagehide);
    globalThis.navigation?.addEventListener('navigate', navigate);
    observer = new MutationObserver(inspect);
    observer.observe(document.body, { subtree: true, childList: true, characterData: true, attributes: true });
    deadline = setTimeout(() => finish(fail(clicked ? 'timeout' : 'no-send', summary())), timeoutMs);
    try {
      window.focus();
      input.focus();
      if (input.tagName === 'TEXTAREA') {
        Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set.call(input, message);
      } else {
        // Quill needs native editing events; assigning DOM text alone does not
        // update its editor state. Select the contents to replace any draft.
        const range = document.createRange();
        range.selectNodeContents(input);
        const selection = getSelection();
        selection.removeAllRanges();
        selection.addRange(range);
        if (!input.textContent.trim()) range.collapse(false);
        if (!document.execCommand('insertText', false, message)) return finish(fail('input-failed', summary()));
      }
      input.dispatchEvent(new Event('input', { bubbles: true }));
      input.dispatchEvent(new Event('change', { bubbles: true }));
      inspect();
    } catch {
      finish(fail('input-failed', summary()));
    }
  });
}

export async function bridgeSelectedTab(browser, action, message) {
  try {
    const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
    if (!Number.isInteger(tab?.id) || typeof tab.url !== 'string') return { error: 'unavailable' };
    const url = new URL(tab.url);
    if (url.protocol !== 'https:' || url.origin !== 'https://gemini.google.com') return { error: 'wrong-origin' };
    if (!/^\/(?:u\/\d+\/)?app(?:\/|$)/.test(url.pathname)) return { error: 'wrong-page' };
    const [result] = await browser.scripting.executeScript({
      target: { tabId: tab.id }, func: runPageBridge, args: [action, message],
    });
    return result?.result ?? { error: 'page-changed' };
  } catch {
    return { error: 'unavailable' };
  }
}

export function bindPageBridge({ browser, sendButton, captureButton, message, result, status, candidates }) {
  const errors = {
    'blocked': '页面出现验证或限流提示，请停止并人工检查。',
    'busy': '页面仍在生成回答，请等待结束后手动重试。',
    'wrong-page': '请选择 Gemini 对话页面。',
    'wrong-origin': '请选择官方 Gemini 页面。',
    'page-changed': '页面已跳转，操作中断。',
    'not-logged-in': '页面显示登录入口，请先登录。',
    'input-failed': '无法写入编辑器，请确认页面处于活动状态。',
    'no-input': '找不到输入框。',
    'no-send': '找不到可用的发送按钮。',
    'no-answer': '找不到回答容器。',
    'timeout': '等待回答超时。',
    'empty-message': '请输入消息。',
    'unavailable': '无法操作当前页（可能已经跳转或关闭）。',
  };
  let pending = false;
  for (const [button, action] of [[sendButton, 'send'], [captureButton, 'capture']]) {
    button.addEventListener('click', async event => {
      if (!event.isTrusted || pending) return;
      pending = sendButton.disabled = captureButton.disabled = true;
      status.textContent = '处理中…请保持弹窗打开。';
      result.textContent = candidates.textContent = '';
      try {
        const response = await bridgeSelectedTab(browser, action, action === 'send' ? message.value : '');
        status.textContent = response.error ? (errors[response.error] ?? errors.unavailable) : '已取回页面文本。';
        result.textContent = response.text ?? '';
        candidates.textContent = response.candidates?.length ? JSON.stringify(response.candidates, null, 2) : '';
      } finally {
        pending = sendButton.disabled = captureButton.disabled = false;
      }
    });
  }
}
