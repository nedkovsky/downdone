/**
 * Sliding-window per-IP rate limiter (zero dependencies).
 * Protects session creation, REST endpoints, and WebSocket upgrades/auth.
 */

const LOOPBACK_ADDRS = new Set(['127.0.0.1', '::1', '::ffff:127.0.0.1']);

export const DEFAULT_RATE_LIMITS = Object.freeze({
  sessionCreate: { windowMs: 60_000, max: 20 },
  spaceCreate: { windowMs: 60_000, max: 20 },
  spaceJoin: { windowMs: 60_000, max: 10 },
  rest: { windowMs: 60_000, max: 120 },
  wsConnect: { windowMs: 60_000, max: 60 },
  wsAuth: { windowMs: 60_000, max: 30 },
  gateLogin: { windowMs: 15 * 60_000, max: 5 },
});

/**
 * Extract client IP safely. Only trusts reverse-proxy headers when `trustProxy`
 * is explicitly enabled AND the direct peer socket is loopback.
 */
export function extractClientIp(req, { trustProxy = false } = {}) {
  const remote = req?.socket?.remoteAddress || 'unknown';
  if (!trustProxy || !LOOPBACK_ADDRS.has(remote)) {
    return remote;
  }

  const realIp = req.headers?.['x-real-ip'];
  if (typeof realIp === 'string' && realIp.trim().length > 0 && realIp.trim().length <= 64) {
    return realIp.trim();
  }

  const xff = req.headers?.['x-forwarded-for'];
  if (typeof xff === 'string' && xff.trim().length > 0) {
    // Use the rightmost non-empty entry appended by the trusted reverse proxy
    // so clients cannot spoof arbitrary leftmost X-Forwarded-For values.
    const parts = xff.split(',');
    for (let i = parts.length - 1; i >= 0; i -= 1) {
      const candidate = parts[i].trim();
      if (candidate.length > 0 && candidate.length <= 64) {
        return candidate;
      }
    }
  }

  return remote;
}

export class RateLimiter {
  /**
   * @param {object} [options]
   * @param {Record<string, { windowMs: number, max: number }>} [options.limits]
   * @param {number} [options.maxKeysPerBucket]
   */
  constructor(options = {}) {
    const merged = {};
    for (const [name, defaults] of Object.entries(DEFAULT_RATE_LIMITS)) {
      const override = options.limits?.[name];
      merged[name] = {
        windowMs: override?.windowMs ?? defaults.windowMs,
        max: override?.max ?? defaults.max,
      };
    }
    this.limits = merged;
    this.maxKeysPerBucket = options.maxKeysPerBucket ?? 10_000;
    /** @type {Map<string, Map<string, number[]>>} */
    this.buckets = new Map();
    for (const name of Object.keys(this.limits)) {
      this.buckets.set(name, new Map());
    }
  }

  /**
   * Check and record a single event against a named bucket and client key.
   * @param {string} bucketName
   * @param {string} key
   * @param {number} [now]
   * @returns {{ allowed: boolean, remaining: number, retryAfterMs: number }}
   */
  check(bucketName, key, now = Date.now()) {
    const policy = this.limits[bucketName];
    if (!policy || policy.max <= 0) {
      return { allowed: true, remaining: Number.POSITIVE_INFINITY, retryAfterMs: 0 };
    }

    let bucket = this.buckets.get(bucketName);
    if (!bucket) {
      bucket = new Map();
      this.buckets.set(bucketName, bucket);
    }

    const cutoff = now - policy.windowMs;
    let timestamps = bucket.get(key);
    if (timestamps) {
      let firstValid = 0;
      while (firstValid < timestamps.length && timestamps[firstValid] <= cutoff) {
        firstValid += 1;
      }
      if (firstValid > 0) {
        timestamps = timestamps.slice(firstValid);
      }
    } else {
      if (bucket.size >= this.maxKeysPerBucket) {
        this._evictBucket(bucket, cutoff);
      }
      timestamps = [];
    }

    if (timestamps.length >= policy.max) {
      bucket.set(key, timestamps);
      const oldest = timestamps[0];
      const retryAfterMs = Math.max(1, oldest + policy.windowMs - now);
      return { allowed: false, remaining: 0, retryAfterMs };
    }

    timestamps.push(now);
    bucket.set(key, timestamps);
    return {
      allowed: true,
      remaining: Math.max(0, policy.max - timestamps.length),
      retryAfterMs: 0,
    };
  }

  /**
   * Remove expired entries across all buckets.
   * @param {number} [now]
   */
  sweep(now = Date.now()) {
    for (const [name, bucket] of this.buckets.entries()) {
      const policy = this.limits[name];
      if (!policy) continue;
      const cutoff = now - policy.windowMs;
      for (const [key, timestamps] of bucket.entries()) {
        let firstValid = 0;
        while (firstValid < timestamps.length && timestamps[firstValid] <= cutoff) {
          firstValid += 1;
        }
        if (firstValid >= timestamps.length) {
          bucket.delete(key);
        } else if (firstValid > 0) {
          bucket.set(key, timestamps.slice(firstValid));
        }
      }
    }
  }

  _evictBucket(bucket, cutoff) {
    for (const [key, timestamps] of bucket.entries()) {
      if (timestamps.length === 0 || timestamps[timestamps.length - 1] <= cutoff) {
        bucket.delete(key);
      }
    }
    if (bucket.size >= this.maxKeysPerBucket) {
      // Evict oldest-inserted key (Map preserves insertion order)
      const firstKey = bucket.keys().next().value;
      if (firstKey !== undefined) {
        bucket.delete(firstKey);
      }
    }
  }
}
