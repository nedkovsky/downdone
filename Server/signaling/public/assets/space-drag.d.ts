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

export function createDragHost(): {
  readonly nextDeadline: bigint | null;
  begin(binding: DragBinding, writer: boolean, target: DragTarget, version: string, now: bigint): DragResult<DragGrant>;
  preview(binding: DragBinding, token: number, seq: number, x: number, y: number, now: bigint): DragGrant | null;
  finish(binding: DragBinding, token: number, target: DragTarget | null, version: string | null,
         x: number, y: number, now: bigint): { released: DragGrant | null; value: DragPosition | null };
  cancel(binding: DragBinding): DragGrant[];
  clear(): DragGrant[];
  expire(now: bigint): DragGrant[];
};
