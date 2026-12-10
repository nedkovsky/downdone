import test from 'node:test';
import assert from 'node:assert/strict';
import { normalizeNoteUrl, parseNoteLinks, requestOpenNoteLink } from '../src/utils/noteLinks.ts';

const links = (value: string) => parseNoteLinks(value).filter((part) => part.type === 'link');

test('mixed text keeps unicode and finds multiple http/www links', () => {
  const text = 'Привет 👋 https://example.com/😀?q=1, then www.example.org and done';
  const parts = parseNoteLinks(text);
  assert.equal(parts.map((part) => part.type).join(','), 'text,link,text,link,text');
  assert.equal(parts[1].type === 'link' && parts[1].text, 'https://example.com/😀?q=1');
  assert.equal(parts[3].type === 'link' && parts[3].url, 'https://www.example.org/');
  assert.equal(parts[0].type === 'text' && parts[0].text, 'Привет 👋 ');
});

test('trailing punctuation and balanced parentheses are handled', () => {
  assert.equal(
    links('See https://en.wikipedia.org/wiki/Foo_(bar).').at(0)?.url,
    'https://en.wikipedia.org/wiki/Foo_(bar)',
  );
  assert.equal(
    links('(https://example.com/path), next').at(0)?.text,
    'https://example.com/path',
  );
  assert.equal(links('https://example.com/a].').at(0)?.url, 'https://example.com/a');
});

test('uppercase WWW prefix is normalized to https', () => {
  const part = links('WWW.EXAMPLE.COM/path').at(0);
  assert.equal(part?.type, 'link');
  assert.equal(part?.type === 'link' && part.text, 'WWW.EXAMPLE.COM/path');
  assert.equal(part?.type === 'link' && part.url, 'https://www.example.com/path');
});

test('malicious schemes and inert html stay plain text', () => {
  const text = 'javascript:alert(1) data:text/html file:///etc/passwd <b>HTML</b>';
  assert.deepEqual(parseNoteLinks(text), [{ type: 'text', text }]);
  assert.equal(normalizeNoteUrl('javascript:alert(1)'), null);
  assert.equal(normalizeNoteUrl('file:///etc/passwd'), null);
});

test('confirmation cancel and failure never call the opener', async () => {
  let opened: string[] = [];
  const open = async (url: string) => { opened.push(url); };

  assert.equal(await requestOpenNoteLink('https://example.com/', async () => false, open), false);
  await assert.rejects(requestOpenNoteLink('https://example.com/', async () => {
    throw new Error('dialog failed');
  }, open));
  assert.deepEqual(opened, []);
});

test('confirmation opens the normalized safe url only after affirmative', async () => {
  const seen: string[] = [];
  const opened: string[] = [];
  const result = await requestOpenNoteLink(
    'https://example.com/a_(b)',
    async (url) => { seen.push(url); return true; },
    async (url) => { opened.push(url); },
  );
  assert.equal(result, true);
  assert.deepEqual(seen, ['https://example.com/a_(b)']);
  assert.equal(opened.length, 1);
  assert.equal(new URL(opened[0]).protocol, 'https:');
});
