import assert from 'node:assert/strict';
import { createSignalingServer } from '../src/server.mjs';

const app = createSignalingServer({ logger: () => {} });
try {
  const address = await app.start(0);
  const base = `http://127.0.0.1:${address.port}`;
  const html = await (await fetch(base)).text();
  assert.match(html, /<html lang="en">/);
  assert.match(html, /<footer[^>]*>[\s\S]*<select id="site-language"/);
  const options = [...html.matchAll(/<option value="([^"]+)" lang="\1">/g)].map(match => match[1]);
  assert.equal(new Set(options).size, 17);
  assert.equal(options[0], 'en');
  const keys = new Set([...html.matchAll(/\bdata-l10n(?:-[a-z-]+)?="([^"]+)"/g)].map(match => match[1]));
  for (const [file, mime] of [['site-language.js', 'application/javascript'], ['site-locales.json', 'application/json']]) {
    const response = await fetch(`${base}/assets/${file}`);
    assert.equal(response.status, 200);
    assert.ok(response.headers.get('content-type').startsWith(mime));
    const policy = response.headers.get('content-security-policy');
    assert.match(policy, /script-src 'self'/);
    assert.match(policy, /style-src 'self'/);
    assert.doesNotMatch(policy, /unsafe-inline|unsafe-eval/);
    if (file !== 'site-locales.json') continue;
    const catalog = await response.json();
    assert.deepEqual(Object.keys(catalog).sort(), options.slice(1).sort());
    for (const [locale, translations] of Object.entries(catalog)) {
      assert.deepEqual(new Set(Object.keys(translations)), keys, locale);
      for (const [key, text] of Object.entries(translations)) {
        assert.ok(typeof text === 'string' && text.trim(), `${locale}/${key}`);
        assert.equal((text.match(/\*/g) ?? []).length % 2, 0, `${locale}/${key} inline labels`);
      }
    }
  }
  console.log('Landing page language selector, 17 languages, complete translations, and strict CSP passed.');
} finally {
  await app.stop();
}
