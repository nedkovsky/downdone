const form = document.getElementById('gate-form');
const pinInput = document.getElementById('gate-pin');
const submitBtn = document.getElementById('gate-submit');
const errorBox = document.getElementById('gate-error');

if (form && pinInput && submitBtn && errorBox) {
  form.addEventListener('submit', async (event) => {
    event.preventDefault();
    const pin = pinInput.value.trim();
    if (!pin) {
      errorBox.textContent = 'Enter your access code';
      pinInput.focus();
      return;
    }

    errorBox.textContent = '';
    submitBtn.disabled = true;

    try {
      const res = await fetch('/gate/api/login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'same-origin',
        body: JSON.stringify({ pin }),
      });

      if (res.ok) {
        if (window.location.pathname === '/gate/page') {
          window.location.replace('/');
        } else {
          window.location.reload();
        }
        return;
      }

      if (res.status === 429) {
        errorBox.textContent = 'Too many attempts. Please try again later.';
      } else if (res.status === 401) {
        errorBox.textContent = 'Incorrect access code';
        pinInput.value = '';
        pinInput.focus();
      } else {
        errorBox.textContent = 'Sign-in failed. Please try again later.';
      }
    } catch {
      errorBox.textContent = 'Connection failed. Please try again.';
    } finally {
      submitBtn.disabled = false;
    }
  });
}
