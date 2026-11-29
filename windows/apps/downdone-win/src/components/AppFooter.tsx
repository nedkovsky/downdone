import type { MouseEvent } from 'react';
import { api } from '../api/tauri';
import { resolveLanguage } from '../i18n/translations';
import type { Language } from '../types/ipc';

export function AppFooter({ language, run }: {
  language: Language;
  run: (action: () => Promise<unknown>) => void;
}) {
  const ru = resolveLanguage(language) === 'ru';
  const open = (event: MouseEvent<HTMLAnchorElement>, url: string) => {
    event.preventDefault();
    run(() => api.openUrl(url));
  };
  const link = (label: string, url: string) => <a href={url} onClick={event => open(event, url)}>{label}</a>;

  return <footer className="app-footer">
    <nav aria-label="DownDone">
      {link(ru ? 'Сайт' : 'Website', 'https://downdone.denbych.com')}
      {link('GitHub', 'https://github.com/nedkovsky/downdone')}
    </nav>
    <p>{link(ru ? 'Автор — denbych' : 'Made by denbych', 'https://denbych.com')}</p>
  </footer>;
}
