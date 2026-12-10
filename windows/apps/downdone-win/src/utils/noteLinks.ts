export type NoteSegment =
  | { type: 'text'; text: string }
  | { type: 'link'; text: string; url: string };

const URL_PATTERN = /(?:https?:\/\/|www\.)[^\s<>"'`]+/giu;

function count(value: string, char: string): number {
  let total = 0;
  for (const item of value) if (item === char) total += 1;
  return total;
}

function trimTrailing(value: string): string {
  let end = value.length;
  while (end > 0 && '.,;:!?，。；：！？'.includes(value[end - 1])) end -= 1;
  const pairs: Array<[string, string]> = [['(', ')'], ['[', ']'], ['{', '}']];
  for (const [open, close] of pairs) {
    while (end > 0 && value[end - 1] === close) {
      const candidate = value.slice(0, end - 1);
      if (count(candidate, close) < count(candidate, open)) break;
      end -= 1;
    }
  }
  return value.slice(0, end);
}

export function isSafeNoteUrl(value: string): boolean {
  try {
    const url = new URL(value);
    return url.protocol === 'http:' || url.protocol === 'https:';
  } catch {
    return false;
  }
}

export function normalizeNoteUrl(value: string): string | null {
  const candidate = /^www\./i.test(value) ? `https://${value}` : value;
  try {
    const url = new URL(candidate);
    if (url.protocol !== 'http:' && url.protocol !== 'https:') return null;
    return url.toString();
  } catch {
    return null;
  }
}

/** Turns only http(s)/www text spans into presentation links. The source stays plain text. */
export function parseNoteLinks(text: string): NoteSegment[] {
  const segments: NoteSegment[] = [];
  let cursor = 0;
  URL_PATTERN.lastIndex = 0;
  for (const match of text.matchAll(URL_PATTERN)) {
    const start = match.index ?? 0;
    if (start > cursor && /[\p{L}\p{N}_]/u.test(text[start - 1])) continue;
    const trimmed = trimTrailing(match[0]);
    const url = normalizeNoteUrl(trimmed);
    if (!url) continue;
    if (start > cursor) segments.push({ type: 'text', text: text.slice(cursor, start) });
    segments.push({ type: 'link', text: trimmed, url });
    cursor = start + trimmed.length;
  }
  if (cursor < text.length) segments.push({ type: 'text', text: text.slice(cursor) });
  return segments;
}

/** Opens only after an affirmative confirmation; cancelled or failed prompts never call open. */
export async function requestOpenNoteLink(
  url: string,
  confirm: (url: string) => Promise<boolean>,
  open: (url: string) => Promise<unknown>,
): Promise<boolean> {
  if (!isSafeNoteUrl(url)) return false;
  if (!(await confirm(url))) return false;
  await open(url);
  return true;
}
