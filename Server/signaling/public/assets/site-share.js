(() => {
  const button = document.getElementById('copy-site-link');
  const status = document.getElementById('site-share-status');
  const fallback = document.getElementById('site-share-fallback');
  const input = document.getElementById('site-share-url');
  if (!button || !status || !fallback || !input) return;
  const label = button.querySelector('span');
  const copyLabel = () => button.dataset.copyLabel ?? 'Copy link';
  let reset;
  button.addEventListener('click', async () => {
    clearTimeout(reset);
    button.disabled = true;
    status.textContent = '';
    try {
      await navigator.clipboard.writeText(input.value);
      fallback.hidden = true;
      label.textContent = status.dataset.copySuccessLabel ?? 'Copied!';
      status.textContent = status.dataset.copySuccess ?? 'Link copied to clipboard.';
      reset = setTimeout(() => { label.textContent = copyLabel(); }, 2500);
    } catch {
      label.textContent = copyLabel();
      fallback.hidden = false;
      status.textContent = status.dataset.copyFailure ?? 'Select and copy the link below.';
      input.focus();
      input.select();
    } finally {
      button.disabled = false;
    }
  });
})();
