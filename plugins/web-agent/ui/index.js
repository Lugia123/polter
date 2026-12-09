// Consume the settings host's existing read-only response. No new message
// method, file access or network capability is needed for presentation.
(async () => {
  let presentation;
  if (typeof window.polter?.settings === 'function') {
    // The host's language is not necessarily the WebView's navigator language.
    try { presentation = (await window.polter.settings())?.presentation; } catch {}
  } else {
    // A file preview has a different bridge, with the existing look tokens.
    // Its language follows the browser fallback used by other preview pages.
    const lang = (navigator.language || 'en').toLowerCase();
    const locales = /^(zh-hans(?:-|$)|zh-cn$|zh-sg$|zh$)/.test(lang) ? ['zh-Hans'] : [];
    let look;
    try { look = await window.polter?.look?.(); } catch {}
    presentation = { locales, font: look?.font, size: look?.size };
  }
  const root = document.documentElement;
  if (Array.isArray(presentation?.locales) && presentation.locales.includes('zh-Hans')) {
    root.lang = 'zh-Hans';
    document.title = 'Web Agent · 配置';
    for (const node of document.querySelectorAll('[data-zh-hans]')) {
      node.textContent = node.getAttribute('data-zh-hans');
    }
  }
  if (typeof presentation?.font?.ui === 'string' && presentation.font.ui) {
    root.style.setProperty('--polter-ui-font', JSON.stringify(presentation.font.ui));
  }
  for (const [key, property] of [['body', '--polter-body-size'], ['min', '--polter-min-size']]) {
    const size = presentation?.size?.[key];
    if (Number.isFinite(size) && size > 0) root.style.setProperty(property, size + 'px');
  }
})();
