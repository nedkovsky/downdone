import { SpaceDownloadActions } from './SpaceDownloadActions';
import { onSpaceDownload } from '../p2p/spaceDownloads';
import { useEffect, useRef, useState } from 'react';
import { LayoutDashboard, List } from 'lucide-react';
import type { createTranslator } from '../i18n/translations';
import { invoke } from '@tauri-apps/api/core';
import {
  canMoveCard,
  connectSpaceGuest,
  createTauriSpaceGuestAdapter,
  type SpaceCatalog,
} from '../p2p/spaceGuestChannel';
import './SpaceGuestPanel.css';

type Item = SpaceCatalog['items'][number];
type Connection = ReturnType<typeof connectSpaceGuest>;
type Props = { link: string; t: ReturnType<typeof createTranslator>; dismiss?: () => void };
type Move = (item: Item, x: number, y: number) => void;

function positioned(item: Item) {
  return [item.board_x, item.board_y].every(v => typeof v === 'number' && Math.abs(v) <= 100000)
    && [item.board_width, item.board_height].every(v => typeof v === 'number' && v > 0 && v <= 4096);
}

function GuestCard({ item, move, origin, actions }: { item: Item; actions?: React.ReactNode; move?: Move; origin?: [number, number] }) {
  const drag = useRef<{ id: number; x: number; y: number; original: Item } | null>(null);
  const [offset, setOffset] = useState([0, 0]);
  function reset() { drag.current = null; setOffset([0, 0]); }
  return <article
    className={move ? 'movable' : undefined}
    style={origin ? {
      position: 'absolute', left: Number(item.board_x) - origin[0], top: Number(item.board_y) - origin[1],
      width: Number(item.board_width), height: Number(item.board_height),
      zIndex: Number.isSafeInteger(item.board_z_index) ? Number(item.board_z_index) : 0,
      transform: 'translate(' + offset[0] + 'px,' + offset[1] + 'px)',
    } : undefined}
    tabIndex={move ? 0 : undefined}
    onKeyDown={e => {
      if (!move || !['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown'].includes(e.key)) return;
      e.preventDefault();
      if (e.repeat) return;
      move(item, Number(item.board_x) + (e.key === 'ArrowLeft' ? -10 : e.key === 'ArrowRight' ? 10 : 0),
        Number(item.board_y) + (e.key === 'ArrowUp' ? -10 : e.key === 'ArrowDown' ? 10 : 0));
    }}
    onPointerDown={e => {
      if (!move || e.button !== 0 || drag.current) return;
      e.currentTarget.setPointerCapture(e.pointerId);
      drag.current = { id: e.pointerId, x: e.clientX, y: e.clientY, original: item };
    }}
    onPointerMove={e => {
      const d = drag.current;
      if (d?.id === e.pointerId) setOffset([e.clientX - d.x, e.clientY - d.y]);
    }}
    onLostPointerCapture={e => { if (drag.current?.id === e.pointerId) reset(); }}
    onPointerUp={e => {
      const d = drag.current;
      if (d?.id !== e.pointerId) return;
      reset();
      const dx = e.clientX - d.x, dy = e.clientY - d.y;
      if (Math.hypot(dx, dy) >= 3) move?.(d.original, Number(d.original.board_x) + dx, Number(d.original.board_y) + dy);
    }}>
    <strong>{typeof item.title === 'string' ? item.title : item.item_id}</strong>
    {typeof item.owner_display_name === 'string' && <small>{item.owner_display_name}</small>}
    {typeof item.note_text === 'string' && <span>{item.note_text}</span>}
    {typeof item.link_url === 'string' && <span>{item.link_url}</span>}
    {actions}
  </article>;
}

export function SpaceGuestPanel({ link, t, dismiss }: Props) {
  const connection = useRef<Connection | null>(null);
  const [name, setName] = useState('');
  const [pin, setPin] = useState('');
  const [role, setRole] = useState('viewer');
  const [catalog, setCatalog] = useState<SpaceCatalog>();
  const [board, setBoard] = useState<boolean>();
  const [status, setStatus] = useState('');
  const [, updateFiles] = useState(0);
  const [failed, setFailed] = useState(false);
  useEffect(() => () => {
    const active = connection.current;
    connection.current = null;
    active?.close();
  }, []);
  function join() {
    if (connection.current) return;
    setFailed(false);
    setStatus(t('checking'));
    setPin('');
    try {
      const nativeGuest = import.meta.env.DEV && typeof window !== 'undefined' && '__TAURI_INTERNALS__' in window
        ? createTauriSpaceGuestAdapter(invoke)
        : undefined;
      const active: Connection = connectSpaceGuest(link, name, pin, event => {
        if (event.type === 'checking' || connection.current !== active) return;
        switch (event.type) {
          case 'waitingForApproval': setStatus(t('p2pStatusWaiting')); break;
          case 'admitted': setRole(event.role); setStatus(t('p2pStatusConnecting')); break;
          case 'fileStatus': updateFiles(n => n + 1); break;
          case 'catalog': setCatalog(event.catalog); setStatus(''); break;
          case 'moveResult': setFailed(!['applied', 'duplicate'].includes(event.status)); break;
          case 'ended':
            connection.current = null;
            setCatalog(undefined);
            setStatus('');
            setFailed(true);
        }
      }, undefined, undefined, nativeGuest ? { nativeGuest, identityMode: 'auto', onDownload: onSpaceDownload } : { onDownload: onSpaceDownload });
      connection.current = active;
    } catch { setFailed(true); setStatus(''); }
  }
  const move: Move = (item, x, y) => {
    const active = connection.current;
    active?.move(item, x, y).catch(() => { if (active === connection.current) setFailed(true); });
  };
  const items = catalog?.items ?? [];
  const available = items.length > 0 && items.every(positioned);
  const showBoard = available && (board ?? catalog?.space.preferred_view === 'board');
  const origin: [number, number] | undefined = showBoard ? [
    items.reduce((min, i) => Math.min(min, Number(i.board_x)), 0) - 24,
    items.reduce((min, i) => Math.min(min, Number(i.board_y)), 0) - 24,
  ] : undefined;
  return <section className="space-guest">
    <div className="share-row-actions">
      <strong>{catalog?.space.title ?? t('spaces')}</strong>
      {available && <button type="button" aria-label={t('spaces')} aria-pressed={showBoard}
        onClick={() => setBoard(!showBoard)}>{showBoard ? <List size={16} /> : <LayoutDashboard size={16} />}</button>}
      <button type="button" onClick={dismiss}>{t(catalog ? 'close' : 'cancel')}</button>
    </div>
    {failed && <p role="alert">{t('statusFailed')}</p>}
    {status && <p role="status">{status}</p>}
    {!catalog && !status && <form className="share-row-actions" onSubmit={e => { e.preventDefault(); join(); }}>
      <input required maxLength={80} aria-label={t('displayName')} placeholder={t('displayName')}
        value={name} onChange={e => setName(e.target.value)} />
      <input type="password" inputMode="numeric" autoComplete="off" aria-label="PIN" placeholder="PIN"
        required maxLength={4} pattern="[0-9]{4}" value={pin} onChange={e => setPin(e.target.value)} />
      <button disabled={!name.trim() || !/^[0-9]{4}$/.test(pin)}>{t('accept')}</button>
    </form>}
    {catalog && <div className={showBoard ? 'guest-board' : 'guest-list'}>
      {!items.length && t('empty')}
      {items.map(item => <GuestCard key={item.item_id} item={item} origin={origin}
        actions={item.kind === 'file' && connection.current && <SpaceDownloadActions t={t}
          queue={connection.current} itemId={item.item_id} size={Number(item.file_size_bytes)}
          name={String(item.title ?? item.item_id)}
          available={connection.current.fileStatus(item.item_id)?.isOriginalVerified === true} />}
        move={showBoard && canMoveCard(role, item) ? move : undefined} />)}
    </div>}
  </section>;
}
