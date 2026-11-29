(() => {
  const key = 'downdone.site.theme';
  const themes = new Set(['system', 'light', 'dark']);
  let theme = 'system';
  try {
    const saved = localStorage.getItem(key);
    if (themes.has(saved)) theme = saved;
  } catch { /* System appearance also works when browser storage is unavailable. */ }
  const apply = () => {
    document.documentElement.dataset.theme = theme;
    document.querySelectorAll('[data-set-theme]').forEach(button => {
      button.setAttribute('aria-pressed', String(button.dataset.setTheme === theme));
    });
  };
  apply();
  document.addEventListener('DOMContentLoaded', () => {
    document.querySelectorAll('[data-set-theme]').forEach(button => {
      button.addEventListener('click', () => {
        const next = button.dataset.setTheme;
        if (!themes.has(next)) return;
        theme = next;
        try { localStorage.setItem(key, theme); } catch { /* Keep the selection for this page. */ }
        apply();
      });
    });
    apply();
  });
  window.addEventListener('storage', event => {
    if (event.key !== key) return;
    theme = themes.has(event.newValue) ? event.newValue : 'system';
    apply();
  });
})();
