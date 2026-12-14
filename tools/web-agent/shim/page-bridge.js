// Serialized into the shim-owned Chrome tab by the AppleScript driver.
export async function runPageBridge(message, timeoutMs = 120000, quietMs = 2500) {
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
  if (typeof message !== 'string' || !message.trim()) return fail('empty-message');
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
