import type { Language } from '../types/ipc';
import { resolveLanguage, translate } from '../i18n/translations';
export function formatBytes(bytes: number | null | undefined): string { if (bytes == null || !Number.isFinite(bytes)) return '—'; const n = Math.max(0, bytes); if (n < 1024) return `${n} B`; const units = ['KB', 'MB', 'GB', 'TB']; let value = n / 1024; let i = 0; while (value >= 1024 && i < units.length - 1) { value /= 1024; i++; } return `${value.toFixed(value < 10 ? 1 : 0)} ${units[i]}`; }
export function formatSpeed(bytes: number | null | undefined): string {
  if (bytes == null || !(bytes > 0)) return '—';
  const bits = bytes * 8;
  if (bits < 1_000_000) return `${(bits / 1_000).toFixed(0)} Kbit/s`;
  if (bits < 1_000_000_000) return `${(bits / 1_000_000).toFixed(1)} Mbit/s`;
  return `${(bits / 1_000_000_000).toFixed(2)} Gbit/s`;
}
export function formatEta(seconds: number | null | undefined): string { if (seconds == null || !Number.isFinite(seconds) || seconds < 0) return '—'; const s = Math.floor(seconds); const pad = (n: number) => String(n).padStart(2, '0'); return s >= 3600 ? `${pad(Math.floor(s / 3600))}:${pad(Math.floor(s / 60) % 60)}:${pad(s % 60)}` : `${pad(Math.floor(s / 60))}:${pad(s % 60)}`; }
export function formatRelativeDate(value: string | null, language: Language = 'system'): string { if (!value) return '—'; const date = new Date(value); if (Number.isNaN(date.getTime())) return '—'; const today = new Date(); const start = new Date(today.getFullYear(), today.getMonth(), today.getDate()); const yesterday = new Date(start); yesterday.setDate(yesterday.getDate() - 1); const tomorrow = new Date(start); tomorrow.setDate(tomorrow.getDate() + 1); if (date >= start && date < tomorrow) return translate(language, 'today'); if (date >= yesterday && date < start) return translate(language, 'yesterday'); return date.toLocaleDateString(resolveLanguage(language)); }
export function truncateMiddle(value: string, maxLength: number): string { if (value.length <= maxLength) return value; if (maxLength <= 1) return maxLength === 1 ? '…' : ''; const left = Math.ceil((maxLength - 1) / 2); return `${value.slice(0, left)}…${value.slice(-(maxLength - 1 - left) || value.length)}`; }
