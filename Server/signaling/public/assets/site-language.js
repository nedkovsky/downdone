(() => {
  const select = document.getElementById('site-language');
  if (!select) return;

  const key = 'downdone.site.language';
  const languages = new Set(Array.from(select.options, option => option.value));
  const attributes = ['aria-label', 'title', 'content', 'data-copy-label', 'data-copy-success-label',
    'data-copy-success', 'data-copy-failure'];
  const texts = Array.from(document.querySelectorAll('[data-l10n]'), element => ({
    element,
    key: element.dataset.l10n,
    original: Array.from(element.childNodes, node => node.cloneNode(true)),
    slots: Array.from(element.children, child => child.cloneNode(false)),
  }));
  const localizedAttributes = attributes.flatMap(attribute => {
    const marker = `data-l10n-${attribute}`;
    return Array.from(document.querySelectorAll(`[${marker}]`), element => ({
      element, attribute, key: element.getAttribute(marker), original: element.getAttribute(attribute),
    }));
  });

  let catalog;
  let revision = 0;
  const preferredLanguage = () => {
    try {
      const saved = localStorage.getItem(key);
      if (languages.has(saved)) return saved;
    } catch { /* The browser language is available without storage. */ }

    for (const candidate of navigator.languages ?? [navigator.language]) {
      const tag = candidate.toLowerCase();
      const exact = [...languages].find(locale => locale.toLowerCase() === tag);
      if (exact) return exact;
      const primary = tag.split('-')[0];
      const locale = primary === 'zh'
        ? (/^zh-(hant|tw|hk|mo)(-|$)/.test(tag) ? 'zh-Hant' : 'zh-Hans')
        : primary === 'in' ? 'id' : primary;
      if (languages.has(locale)) return locale;
    }
    return 'en';
  };

  const renderText = ({ element, key, original, slots }, translation) => {
    const value = translation?.[key];
    if (typeof value !== 'string') {
      element.replaceChildren(...original.map(node => node.cloneNode(true)));
      return;
    }
    // Asterisks surround the translated labels for the existing inline links and emphasis.
    const segments = slots.length === 0 ? [value] : value.split('*');
    if (segments.length !== slots.length * 2 + 1) {
      element.replaceChildren(...original.map(node => node.cloneNode(true)));
      return;
    }
    element.replaceChildren(...segments.map((text, index) => {
      if (index % 2 === 0) return text;
      const inline = slots[(index - 1) / 2].cloneNode(false);
      inline.textContent = text;
      return inline;
    }));
  };

  const apply = async (locale, save = false) => {
    const current = ++revision;
    let translation;
    if (locale !== 'en') {
      try {
        catalog ??= fetch('/assets/site-locales.json?v=device-sharing').then(response => {
          if (!response.ok) throw new Error('Language catalog unavailable');
          return response.json();
        });
        translation = (await catalog)[locale];
      } catch {
        catalog = undefined;
      }
    }
    if (current !== revision) return;
    const active = translation ? locale : 'en';
    document.documentElement.lang = active;
    select.value = active;
    document.getElementById('site-share-status').textContent = '';
    for (const entry of texts) renderText(entry, translation);
    for (const { element, attribute, key, original } of localizedAttributes) {
      const value = translation?.[key] ?? original;
      if (value === null) element.removeAttribute(attribute);
      else element.setAttribute(attribute, value);
    }
    if (save && active === locale) {
      try { localStorage.setItem(key, active); } catch { /* Keep the choice on this page. */ }
    }
  };

  select.closest('.site-language').hidden = false;
  select.addEventListener('change', () => void apply(select.value, true));
  void apply(preferredLanguage());
})();
