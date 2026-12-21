import { de } from './locales/de.ts';
import { en, type TranslationDict } from './locales/en.ts';
import { es } from './locales/es.ts';
import { fr } from './locales/fr.ts';
import { id } from './locales/id.ts';
import { it } from './locales/it.ts';
import { ja } from './locales/ja.ts';
import { ko } from './locales/ko.ts';
import { nl } from './locales/nl.ts';
import { pl } from './locales/pl.ts';
import { ptBR } from './locales/pt-BR.ts';
import { ru } from './locales/ru.ts';
import { tr } from './locales/tr.ts';
import { uk } from './locales/uk.ts';
import { vi } from './locales/vi.ts';
import { zhHans } from './locales/zh-Hans.ts';
import { zhHant } from './locales/zh-Hant.ts';

export type SupportedLanguage =
  | 'en'
  | 'ru'
  | 'zh-Hans'
  | 'zh-Hant'
  | 'es'
  | 'de'
  | 'fr'
  | 'ja'
  | 'ko'
  | 'pt-BR'
  | 'it'
  | 'tr'
  | 'pl'
  | 'uk'
  | 'nl'
  | 'id'
  | 'vi';

export type LanguageSetting = 'system' | SupportedLanguage;

export const SUPPORTED_LANGUAGES: ReadonlyArray<{
  code: SupportedLanguage;
  nativeName: string;
}> = [
  { code: 'en', nativeName: 'English' },
  { code: 'ru', nativeName: 'Русский' },
  { code: 'zh-Hans', nativeName: '简体中文' },
  { code: 'zh-Hant', nativeName: '繁體中文' },
  { code: 'es', nativeName: 'Español' },
  { code: 'de', nativeName: 'Deutsch' },
  { code: 'fr', nativeName: 'Français' },
  { code: 'ja', nativeName: '日本語' },
  { code: 'ko', nativeName: '한국어' },
  { code: 'pt-BR', nativeName: 'Português (Brasil)' },
  { code: 'it', nativeName: 'Italiano' },
  { code: 'tr', nativeName: 'Türkçe' },
  { code: 'pl', nativeName: 'Polski' },
  { code: 'uk', nativeName: 'Українська' },
  { code: 'nl', nativeName: 'Nederlands' },
  { code: 'id', nativeName: 'Bahasa Indonesia' },
  { code: 'vi', nativeName: 'Tiếng Việt' },
];

export const translations: Record<SupportedLanguage, TranslationDict> = {
  en,
  ru,
  'zh-Hans': zhHans,
  'zh-Hant': zhHant,
  es,
  de,
  fr,
  ja,
  ko,
  'pt-BR': ptBR,
  it,
  tr,
  pl,
  uk,
  nl,
  id,
  vi,
};

export type TranslationKey = keyof typeof en;
export type { TranslationDict };

const PRIMARY_SUBTAG_MAP: Record<string, SupportedLanguage> = {
  en: 'en',
  ru: 'ru',
  es: 'es',
  de: 'de',
  fr: 'fr',
  ja: 'ja',
  ko: 'ko',
  pt: 'pt-BR',
  it: 'it',
  tr: 'tr',
  pl: 'pl',
  uk: 'uk',
  nl: 'nl',
  id: 'id',
  in: 'id',
  vi: 'vi',
};

function matchLanguageTag(raw: string | null | undefined): SupportedLanguage | null {
  if (!raw) return null;
  const normalized = raw.trim().replace(/_/g, '-').toLowerCase();
  if (!normalized || normalized === 'system') return null;

  if (
    normalized === 'zh-hant' ||
    normalized.startsWith('zh-hant-') ||
    normalized === 'zh-tw' ||
    normalized.startsWith('zh-tw-') ||
    normalized === 'zh-hk' ||
    normalized.startsWith('zh-hk-') ||
    normalized === 'zh-mo' ||
    normalized.startsWith('zh-mo-')
  ) {
    return 'zh-Hant';
  }
  if (normalized === 'zh' || normalized.startsWith('zh-')) {
    return 'zh-Hans';
  }

  const primary = normalized.split('-')[0];
  return PRIMARY_SUBTAG_MAP[primary] ?? null;
}

export function resolveLanguage(language: string): SupportedLanguage {
  if (language && language !== 'system') {
    return matchLanguageTag(language) ?? 'en';
  }

  if (typeof navigator !== 'undefined') {
    const direct = matchLanguageTag(navigator.language);
    if (direct) return direct;

    if (Array.isArray(navigator.languages)) {
      for (const candidate of navigator.languages) {
        const matched = matchLanguageTag(candidate);
        if (matched) return matched;
      }
    }
  }

  return 'en';
}

export function translate(
  language: string,
  key: TranslationKey,
  params?: Record<string, string | number>,
): string {
  const dict = translations[resolveLanguage(language)] ?? en;
  let value = dict[key] ?? en[key];
  if (params) {
    for (const [paramKey, paramValue] of Object.entries(params)) {
      value = value.replaceAll(`{${paramKey}}`, String(paramValue));
    }
  }
  return value;
}

export function createTranslator(language: string) {
  return (key: TranslationKey, params?: Record<string, string | number>) =>
    translate(language, key, params);
}

const fewFiles = { ru: 'файла', uk: 'файли', pl: 'pliki' } as const;

export function fileCountNoun(language: string, count: number): string {
  const locale = resolveLanguage(language);
  if (locale === 'ru' || locale === 'uk' || locale === 'pl') {
    const form = new Intl.PluralRules(locale).select(count);
    if (form === 'few') return fewFiles[locale];
    return translate(locale, form === 'one' ? 'file' : 'files');
  }
  return translate(locale, count === 1 ? 'file' : 'files');
}
