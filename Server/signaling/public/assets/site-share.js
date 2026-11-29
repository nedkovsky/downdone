(() => {
  const button = document.getElementById('copy-site-link');
  const status = document.getElementById('site-share-status');
  const fallback = document.getElementById('site-share-fallback');
  const input = document.getElementById('site-share-url');
  if (!button || !status || !fallback || !input) return;
  const label = button.querySelector('span');
  let reset;
  button.addEventListener('click', async () => {
    clearTimeout(reset);
    button.disabled = true;
    status.textContent = '';
    try {
      await navigator.clipboard.writeText(input.value);
      fallback.hidden = true;
      label.textContent = 'Copied!';
      status.textContent = 'Link copied to clipboard.';
      reset = setTimeout(() => { label.textContent = 'Copy link'; }, 2500);
    } catch {
      label.textContent = 'Copy link';
      fallback.hidden = false;
      status.textContent = 'Select and copy the link below.';
      input.focus();
      input.select();
    } finally {
      button.disabled = false;
    }
  });
})();
