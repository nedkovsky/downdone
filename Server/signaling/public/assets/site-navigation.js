(() => {
  const openLinkedDetails = hash => {
    let id;
    try { id = decodeURIComponent(hash.slice(1)); } catch { return; }
    const target = document.getElementById(id);
    if (!target?.matches('details')) return;
    target.open = true;
    return target;
  };

  document.addEventListener('click', event => {
    if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    const link = event.target.closest('a[href^="#"]');
    if (link) openLinkedDetails(link.hash);
  });

  const revealHash = () => {
    openLinkedDetails(location.hash)?.scrollIntoView({ block: 'start' });
  };
  window.addEventListener('hashchange', revealHash);
  revealHash();
})();
