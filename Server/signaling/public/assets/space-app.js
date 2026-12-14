const SPACE_ID_RE = /^[A-Za-z0-9_-]{8,128}$/;
const INVITE_ID_RE = /^[A-Za-z0-9_-]{4,128}$/;
const SECRET_B64U_RE = /^[A-Za-z0-9_-]{43,128}$/;

export function parseSpaceInviteLocation(pathname, search, hash) {
  const pathMatch = /^\/space\/([A-Za-z0-9_-]{8,128})$/.exec(pathname || '');
  if (!pathMatch) {
    return { ok: false, error: 'INVALID_SPACE_URL' };
  }
  const spaceId = pathMatch[1];
  if (!SPACE_ID_RE.test(spaceId)) {
    return { ok: false, error: 'INVALID_SPACE_ID' };
  }

  const params = new URLSearchParams(search || '');
  if (params.has('secret') || params.has('token')) {
    return { ok: false, error: 'FORBIDDEN_QUERY_SECRET' };
  }
  const inviteId = params.get('i') || '';
  if (!INVITE_ID_RE.test(inviteId)) {
    return { ok: false, error: 'MISSING_OR_INVALID_INVITE_ID' };
  }

  const rawFragment = typeof hash === 'string' && hash.startsWith('#') ? hash.slice(1) : '';
  if (!SECRET_B64U_RE.test(rawFragment)) {
    return { ok: false, error: 'MISSING_OR_INVALID_SECRET' };
  }

  return {
    ok: true,
    spaceId,
    inviteId,
    secretB64: rawFragment,
  };
}

function initGuestShell() {
  if (typeof window === 'undefined' || typeof document === 'undefined') {
    return;
  }
  const parsed = parseSpaceInviteLocation(
    window.location.pathname,
    window.location.search,
    window.location.hash,
  );

  // Immediately strip secret fragment from address bar and session history
  if (window.location.hash) {
    window.history.replaceState(null, '', window.location.pathname + window.location.search);
  }

  const statusLine = document.getElementById('space-status-line');
  const joinCard = document.getElementById('space-join-card');
  const errorCard = document.getElementById('space-error-card');
  const errorText = document.getElementById('space-error-text');

  if (!parsed.ok) {
    if (statusLine) statusLine.textContent = 'Invalid invite link';
    if (errorCard) errorCard.hidden = false;
    if (errorText) errorText.textContent = 'This shared space link is missing a valid invite key.';
    return;
  }

  if (statusLine) statusLine.textContent = 'Invite verified locally. Checking room availability…';
  fetch(`/api/v1/spaces/${encodeURIComponent(parsed.spaceId)}/status`, { cache: 'no-store' })
    .then((res) => (res.ok ? res.json() : Promise.reject(new Error(`HTTP ${res.status}`))))
    .then((info) => {
      if (info.state !== 'active') {
        if (statusLine) statusLine.textContent = 'Space unavailable';
        if (errorCard) errorCard.hidden = false;
        if (errorText) {
          errorText.textContent =
            info.state === 'expired'
              ? 'This shared space has expired.'
              : info.state === 'closed'
                ? 'This shared space has been closed by its organizer.'
                : 'Shared space was not found.';
        }
        return;
      }
      if (!info.organizerOnline) {
        if (statusLine) statusLine.textContent = 'Organizer offline — admission paused';
      } else {
        if (statusLine) statusLine.textContent = 'Organizer online — ready to request access';
      }
      if (joinCard) joinCard.hidden = false;
    })
    .catch(() => {
      if (statusLine) statusLine.textContent = 'Unable to reach signaling server';
      if (errorCard) errorCard.hidden = false;
      if (errorText) errorText.textContent = 'Connection error while checking shared space status.';
    });
}

initGuestShell();
