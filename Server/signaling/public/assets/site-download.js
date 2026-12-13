(() => {
  const picker = document.getElementById('mac-download');
  if (!picker) return;
  const trigger = picker.querySelector('summary');

  document.addEventListener('click', event => {
    if (!picker.contains(event.target) || event.target.closest('a')) picker.open = false;
  });
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && picker.open) {
      picker.open = false;
      trigger.focus();
    }
  });
  document.addEventListener('focusin', event => {
    if (!picker.contains(event.target)) picker.open = false;
  });
})();
