export type CursorPoint = { x: number; y: number };
export type CursorFrame = { type: 'SPACE_CURSOR'; v: 1; seq: number } &
  ((CursorPoint & { hide?: never }) | { hide: true });
export type CursorEvent = CursorFrame & { peer_id: string; name: string; color: number; epoch: number };
export interface CursorHandle {
  publish(x: number, y: number): boolean;
  hide(): boolean;
  receive(bytes: ArrayBuffer | Uint8Array): boolean;
  close(): void;
}
export interface CursorConnection {
  role: 'organizer' | 'member' | 'viewer';
  current(): boolean;
  send(bytes: Uint8Array<ArrayBuffer>): void;
}
export interface CursorClock {
  now(): number;
  schedule(fn: () => void, ms: number): number;
  cancel(id: number): void;
}
export function cursorColor(peerId: string): number;
export function smoothCursor(from: CursorPoint, to: CursorPoint, elapsedMs: number): CursorPoint;
export function decodeCursor(bytes: ArrayBuffer | Uint8Array, fromHost: true): CursorEvent | null;
export function decodeCursor(bytes: ArrayBuffer | Uint8Array, fromHost: false): CursorFrame | null;
export function createCursorHost(clock?: CursorClock): {
  attach(options: CursorConnection & { peerId: string; name: string }): CursorHandle;
  close(): void;
};
export function createCursorGuest(options: CursorConnection & {
  selfId: string;
  onCursor(event: CursorEvent): void;
}, clock?: CursorClock): CursorHandle & { reset(): void };
export function connectCursorGuest(options: {
  pc: RTCPeerConnection;
  selfId: string;
  role: 'member' | 'viewer';
  spaceId: string;
  current(): boolean;
  onCursor(event: CursorEvent): void;
  onMessage?: (bytes: ArrayBuffer | Uint8Array) => boolean;
  onDetach?: () => void;
}): Pick<CursorHandle, 'publish' | 'hide' | 'close'> & {
  sync(catalog: import('./space-catalog.js').SpaceCatalog): void;
  isAttached(): boolean;
  isOpen(): boolean;
  sendUnordered(bytes: Uint8Array<ArrayBuffer>): boolean;
};
