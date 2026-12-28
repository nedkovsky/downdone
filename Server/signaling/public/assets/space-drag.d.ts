export type DragBinding = string;
export type DragTarget = Readonly<
  { kind: 'card'; id: string; parent: string } | { kind: 'zone'; id: string; parent: '' }
>;
export type DragGrant = Readonly<{
  binding: DragBinding;
  token: number;
  target: DragTarget;
  version: string;
  seq: number;
  deadline: bigint;
  preview: Readonly<{ x: number; y: number }> | null;
}>;
export type DragPosition = { grant: DragGrant; x: number; y: number };
export type DragResult<T> = { expired: DragGrant[]; value: T | null };

export function createDragHost(initialToken?: number): {
  readonly lastToken: number;
  readonly nextDeadline: bigint | null;
  begin(binding: DragBinding, writer: boolean, target: DragTarget, version: string, now: bigint): DragResult<DragGrant>;
  preview(binding: DragBinding, token: number, seq: number, x: number, y: number, now: bigint): DragGrant | null;
  finish(binding: DragBinding, token: number, target: DragTarget | null, version: string | null,
         x: number, y: number, now: bigint): { released: DragGrant | null; value: DragPosition | null };
  cancel(binding: DragBinding): DragGrant[];
  lease(binding: DragBinding): DragGrant | null;
  activeLeases(): DragGrant[];
  occupied(target: DragTarget): boolean;
  clear(): DragGrant[];
  expire(now: bigint): DragGrant[];
};

export interface DragClock {
  now(): number;
}
export type DragEventStatus = 'granted' | 'denied' | 'released' | 'preview';
export type DragPoint = { x: number; y: number };
export interface DragWireSubscribe {
  type: 'SPACE_DRAG_SUBSCRIBE';
  zone_drag_version: 1 | null;
}
export type DragWireBegin =
  | { type: 'SPACE_DRAG_BEGIN'; item_id: string; revision: string }
  | { type: 'SPACE_DRAG_BEGIN'; target_kind: 'zone'; target_id: string; revision: string }
  | { type: 'SPACE_DRAG_BEGIN'; target_kind: 'card'; target_id: string; revision: string; zone_id: string; zone_revision: string };
export interface DragWireCancel {
  type: 'SPACE_DRAG_CANCEL';
  token: string;
}
export type DragWireEvent =
  | { type: 'SPACE_DRAG_EVENT'; status: 'granted' | 'denied' | 'released'; item_id: string; peer_id: string; token: string }
  | { type: 'SPACE_DRAG_EVENT'; status: 'granted' | 'denied' | 'released'; target_kind: 'zone'; target_id: string; peer_id: string; token: string }
  | { type: 'SPACE_DRAG_EVENT'; status: 'granted' | 'denied' | 'released'; target_kind: 'card'; target_id: string; zone_id: string; peer_id: string; token: string };
export interface DragWirePreview {
  type: 'SPACE_DRAG_PREVIEW';
  token: string;
  seq: number;
  x: number;
  y: number;
}
export interface DragGuestEvent {
  status: DragEventStatus;
  item_id: string;
  peer_id: string;
  token: string;
  point: DragPoint | null;
  target_kind?: 'card' | 'zone';
  target_id?: string;
  zone_id?: string;
}
export interface DragActiveSnapshot {
  token: string;
  item_id: string;
  peer_id: string;
  preview: DragPoint | null;
  target_kind?: 'card' | 'zone';
  target_id?: string;
  zone_id?: string;
}
export interface DragDisplayPosition {
  x: number;
  y: number;
  dragging: boolean;
  token: string | null;
  peer_id: string | null;
}
export interface DragGuestOptions {
  selfId: string;
  role: 'member' | 'viewer' | (() => string);
  spaceId: string;
  current(): boolean;
  sendControl(frame: Uint8Array<ArrayBuffer>): boolean | void;
  sendPreview(frame: Uint8Array<ArrayBuffer>): boolean;
  isPreviewOpen?: () => boolean;
  isUnorderedAttached?: () => boolean;
  onDrag?: (event: DragGuestEvent) => void;
  zoneDrag?: boolean;
}
export interface DragGuestHandle {
  sync(catalog: import('./space-catalog.js').SpaceCatalog): boolean;
  subscribed(): boolean;
  zoneDragSubscribed(): boolean;
  generation(): string | undefined;
  activeDrags(): DragActiveSnapshot[];
  displayPosition(itemOrId: string | Record<string, unknown>): DragDisplayPosition | null;
  displayZonePosition(zoneOrId: string | Record<string, unknown>): DragDisplayPosition | null;
  begin(item: Record<string, unknown>): boolean;
  beginZone(zone: Record<string, unknown>): boolean;
  preview(token: string, x: number, y: number): boolean;
  cancel(token: string): boolean;
  canFinish(item: Record<string, unknown>, x: number, y: number, token: string): boolean;
  canFinishZone(zone: Record<string, unknown>, x: number, y: number, token: string): boolean;
  receiveEvent(bytes: ArrayBuffer | Uint8Array): boolean;
  receivePreview(bytes: ArrayBuffer | Uint8Array): boolean;
  reset(): void;
  close(): void;
}

export function childDisplayPosition(confirmedChild: DragPoint, confirmedZone: DragPoint, previewZone: DragPoint): DragPoint;
export function isDragEventFrame(bytes: unknown): boolean;
export function isDragPreviewFrame(bytes: unknown): boolean;
export function decodeDragSubscribe(bytes: ArrayBuffer | Uint8Array): DragWireSubscribe | null;
export function decodeDragBegin(bytes: ArrayBuffer | Uint8Array, allowExtended?: boolean): DragWireBegin | null;
export function decodeDragCancel(bytes: ArrayBuffer | Uint8Array): DragWireCancel | null;
export function decodeDragEvent(bytes: ArrayBuffer | Uint8Array, allowExtended?: boolean): DragWireEvent | null;
export function decodeDragPreview(bytes: ArrayBuffer | Uint8Array): DragWirePreview | null;
export function createDragGuest(options: DragGuestOptions, clock?: DragClock): DragGuestHandle;
