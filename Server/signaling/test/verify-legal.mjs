import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { createSignalingServer } from '../src/server.mjs';

// Legal disclosures must work for unauthenticated users even with the gate enabled.
const app = createSignalingServer({
  gatePinSha256: crypto.createHash('sha256').update('test-only-pin').digest('hex'),
  gateCookieSecret: crypto.randomBytes(32).toString('hex'),
  logger: () => {},
});
try {
  const address = await app.start(0);
  const base = `http://127.0.0.1:${address.port}`;
  assert.equal((await fetch(`${base}/_auth`)).status, 401);
  for (const route of ['/privacy', '/trademarks', '/branding']) {
    const res = await fetch(base + route);
    assert.equal(res.status, 200);
    assert.match(res.headers.get('content-type'), /text\/html/);
    const csp = res.headers.get('content-security-policy');
    assert.match(csp, /default-src 'none'/);
    assert.match(csp, /style-src 'self'/);
    assert.doesNotMatch(csp, /unsafe-inline|unsafe-eval/);
    assert.equal(res.headers.get('set-cookie'), null);
    const body = await res.text();
    assert.match(body, /DownDone Privacy Policy|Third-party names and trademarks|DownDone branding/);
    assert.match(body, /href="\/assets\/legal\.css"/);
    assert.doesNotMatch(body, /<style\b|\sstyle=|\son\w+=/i);
    const scripts = [...body.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)];
    assert.equal(scripts.length, 1);
    assert.equal(scripts[0][1].trim(), 'src="/assets/site-theme.js"');
    assert.equal(scripts[0][2].trim(), '');
    const head = await fetch(base + route, { method: 'HEAD' });
    assert.equal(head.status, 200);
    assert.equal(head.headers.get('content-length'), res.headers.get('content-length'));
    assert.equal(await head.text(), '');
    const post = await fetch(base + route, { method: 'POST' });
    assert.equal(post.status, 405);
    assert.equal(post.headers.get('allow'), 'GET, HEAD');
  }
  assert.equal((await fetch(`${base}/assets/legal.css`)).status, 200);
  assert.equal((await fetch(`${base}/privacy/extra`)).status, 404);
  console.log('Legal routes passed: public GET/HEAD, method restrictions, strict CSP, stylesheet.');
} finally {
  await app.stop();
}
