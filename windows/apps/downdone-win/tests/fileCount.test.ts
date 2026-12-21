import { test } from 'node:test';
import assert from 'node:assert/strict';
import { fileCountNoun } from '../src/i18n/translations.ts';

test('file counts use the correct plural category including teens and 21', () => {
  const counts = [0, 1, 2, 5, 11, 21, 22];
  const examples = {
    ru: ['файлов', 'файл', 'файла', 'файлов', 'файлов', 'файл', 'файла'],
    uk: ['файлів', 'файл', 'файли', 'файлів', 'файлів', 'файл', 'файли'],
    pl: ['plików', 'plik', 'pliki', 'plików', 'plików', 'plików', 'pliki'],
  };
  for (const [language, expected] of Object.entries(examples)) {
    assert.deepEqual(counts.map(n => fileCountNoun(language, n)), expected);
  }
});
