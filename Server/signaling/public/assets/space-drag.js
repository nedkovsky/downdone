// One in-memory arbiter per room session. Bindings, permissions, target metadata,
// versions and monotonic milliseconds must come from the host, never the wire.
const maxTime = (1n << 64n) - 1n;
const lifetime = 2000n;
const coordinate = n => Number.isFinite(n) && Math.abs(n) <= 1e7;
const identifier = s => typeof s === 'string' && s.length > 0;

function validTarget(target) {
  return identifier(target?.id) && (target.kind === 'zone' ? target.parent === '' :
    target.kind === 'card' && (target.parent === '' || identifier(target.parent)));
}

function conflicts(a, b) {
  if (a.kind === b.kind) return a.id === b.id;
  return a.kind === 'zone' ? a.id === b.parent : b.id === a.parent;
}

export function createDragHost() {
  const active = new Map();
  let lastToken = 0, lastTime = 0n;

  function checkTime(now) {
    if (typeof now !== 'bigint' || now < lastTime || now > maxTime) throw new RangeError('Invalid drag clock');
    lastTime = now;
  }

  function expire(now) {
    checkTime(now);
    const expired = [];
    for (const [binding, grant] of active) {
      if (now < grant.deadline) continue;
      expired.push(grant);
      active.delete(binding);
    }
    return expired;
  }

  return {
    get nextDeadline() {
      let next = null;
      for (const { deadline } of active.values()) {
        if (next === null || deadline < next) next = deadline;
      }
      return next;
    },

    begin(binding, writer, target, version, now) {
      const expired = expire(now);
      if (writer !== true || !identifier(binding) ||
          !validTarget(target) || !identifier(version) || now > maxTime - lifetime ||
          lastToken >= Number.MAX_SAFE_INTEGER || active.size >= 32 || active.has(binding)) {
        return { expired, value: null };
      }
      for (const grant of active.values()) {
        if (conflicts(grant.target, target)) return { expired, value: null };
      }
      const { kind, id, parent } = target;
      const value = Object.freeze({
        binding, token: ++lastToken, target: Object.freeze({ kind, id, parent }),
        version, seq: 0, preview: null, deadline: now + lifetime,
      });
      active.set(binding, value);
      return { expired, value };
    },

    preview(binding, token, seq, x, y, now) {
      checkTime(now);
      const grant = active.get(binding);
      if (!grant || grant.token !== token || now >= grant.deadline || now > maxTime - lifetime ||
          !Number.isSafeInteger(seq) || seq <= grant.seq ||
          !coordinate(x) || !coordinate(y)) return null;
      const next = Object.freeze({ ...grant, seq, preview: Object.freeze({ x, y }), deadline: now + lifetime });
      active.set(binding, next);
      return next;
    },

    finish(binding, token, target, version, x, y, now) {
      checkTime(now);
      const grant = active.get(binding);
      if (!grant || grant.token !== token) return { released: null, value: null };
      active.delete(binding);
      const valid = now < grant.deadline && target?.kind === grant.target.kind && target.id === grant.target.id &&
        target.parent === grant.target.parent && version === grant.version && coordinate(x) && coordinate(y);
      // The caller still checks authorization and version atomically at commit.
      return { released: grant, value: valid ? { grant, x, y } : null };
    },

    cancel(binding) {
      const grant = active.get(binding);
      active.delete(binding);
      return grant ? [grant] : [];
    },

    clear() {
      const released = [...active.values()];
      active.clear();
      return released;
    },

    expire,
  };
}
